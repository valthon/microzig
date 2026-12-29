//! Timed TX and receive windows of the portable IEEE 802.15.4 driver on air.
//! Flash the XIAO nRF52840 Sense with `selftest_ieee802154_timed_peer`, then
//! start this image. It runs by itself: every check prints PASS, FAIL or
//! NO VERDICT with its numbers in microseconds. NO VERDICT means that too little
//! was measured: the run neither failed the check nor passed it. At the end every
//! result line is printed again, for a console that opened late, and then the END
//! line once a second. A run on an idle channel that reads too strong or stuck
//! ends at once with NO VERDICT: reset the board and run it again. A run that
//! loses the peer ends with NO VERDICT too, unless it measured a failure.
//! Channels 25 and 20, PAN 0x1234, ESP short 0x0001, nRF short 0x0003.
//!
//! The nRF52840 captures SFDs in hardware. Frames it sends on both sides of a
//! launch carry its capture of that launch to this clock.
//! docs/design/esp-openthread.md, GAP-launch, has the rules of the verdicts.
const std = @import("std");
const bench = @import("ieee802154_bench.zig");
const cycle_counter = @import("cycle_counter.zig");
const protocol = @import("ieee802154_timed_peer");
const verdict = @import("timed_launch_verdict.zig");
const stack_usage = @import("stack_usage.zig");
const Radio = bench.Interface;
const Span = verdict.Span;
const Us = verdict.Us;
const Verdict = verdict.Verdict;
const portable = bench.hal.radio.ieee802154_portable;

pub const panic = bench.panic;
pub const std_options = bench.std_options;
pub const microzig_options = bench.options();
pub const esp_ieee802154_portable: bench.hal.radio.Portable802154 = .{ .wake = .cpu_interrupt_1 };
pub const ieee802154_enhanced = true;
pub const esp_ieee802154_launch_bench = true;
comptime {
    bench.export_startup();
}

const root = @import("root");

/// The image root is a measuring image: launches may run under an override, so
/// no check of this image can pass.
const measuring = @hasDecl(root, "esp_ieee802154_launch_probe");
/// The image root runs its own cases with this harness: `run_cases`, and
/// `receive_frame` for every frame delivered that is not the peer's own.
const gaps = @hasDecl(root, "run_cases");
const suite = if (measuring or gaps) root.suite else "ieee802154_timed";

/// The suite's name in a result line. A measuring image adds the override
/// that was in force.
pub fn label() []const u8 {
    return if (measuring) root.label() else suite;
}

/// What a coexistence image's other protocol does during a measurement.
pub const Load = enum {
    /// It has not been started.
    none,
    /// It runs and sends nothing.
    idle,
    active,
};

pub const channel = protocol.channel;
pub const step_us = verdict.step_us;
pub const first_us = verdict.first_us;
pub const launch_base = verdict.launch_base;
/// An image root that sets another CPU clock declares it.
const cpu_clk_hz = if (@hasDecl(root, "cpu_clk_hz")) root.cpu_clk_hz else bench.hal.clocks.Config.default.cpu_clk_freq;
pub const cycles_per_us = cpu_clk_hz / 1_000_000;
pub const repeats = 10;
/// How long a call may stay Busy.
const retry_limit_us = 25_000;

const Record = portable.LaunchBench.Record;
const Outcome = @typeInfo(@FieldType(Record, "outcome")).optional.child;

/// What the heap leaves for the main stack. `run` and everything below it take
/// two thirds of it at most, with the driver's own calls and a trap's frame.
const main_stack_len = 24 * 1024;

pub var heap: bench.microzig.Allocator = undefined;
pub var device: bench.Driver = .{};
pub var session: Session = undefined;

pub const extended: [8]u8 = .{ 1, 0, 0, 0, 0, 0, 0, 2 };
/// The MAC key with index 1.
pub const current_key: [16]u8 = @splat(0x22);

/// The run's result lines, which are printed again at its end.
var report: @import("result_report.zig").Report(if (measuring or gaps) root.report_len else 16 * 1024) = .{};

/// Print a line, and once more at the end of the run.
pub fn print(comptime fmt: []const u8, args: anytype) void {
    report.line(fmt, args);
}

pub fn main() void {
    const stack: stack_usage.Main = .paint(@intFromPtr(bench.microzig.utilities.end_of_stack) - main_stack_len);
    session = .{};
    // The launch bench times holds with it.
    cycle_counter.start();
    run() catch |err| session.abandoned("execution", err);
    session.judge_stack("stack_main", .{ .size = stack.len(), .free = stack.untouched() });
    report.replay(suite);
    while (true) {
        std.log.info("SELFTEST {s} END result={s} pass={d} fail={d} no_verdict={d}" ++ (if (measuring) " unmet={d}" else "") ++ " idle_median_dbm={?d} idle_distinct={?d}", .{
            suite,                   session.result(),
            session.tally.passed,    session.tally.failed,
            session.tally.undecided,
        } ++ (if (measuring) .{session.tally.unmet} else .{}) ++ .{
            if (session.idle) |idle| idle.median else null,
            if (session.idle) |idle| idle.distinct else null,
        });
        bench.pause_ms(1000);
    }
}

// Zig keeps a stack slot for every temporary of a function, and an inlined
// function's go in its caller's frame. The cases of a run are `noinline`, so
// that the main stack holds one of them at a time.

fn run() !void {
    if (@hasDecl(root, "prepare_radio")) try root.prepare_radio();
    heap = try bench.microzig.Allocator.init_with_heap(main_stack_len);
    // The driver takes its memory from here. Without enough the start fails.
    print("RESULT {s} start heap_free={d}", .{ label(), heap.free_heap() });
    defer retire(&session);
    errdefer bench.report_failure(suite, &device, false);
    session.radio = try bench.open(&device, heap.allocator(), protocol.dut);
    print("RESULT {s} opened heap_free={d}", .{ label(), heap.free_heap() });
    const s = &session;
    s.radio.set_extended_address(extended);
    try s.radio.set_mac_keys(&.{
        .index = 1,
        .previous = @splat(0x11),
        .current = current_key,
        .next = @splat(0x33),
        .frame_counter = 1,
    });
    try s.radio.receive(channel);
    const accuracy = try s.radio.clock_accuracy();
    const limits: verdict.Limits = .{
        .lateness_us = try s.radio.tx_at_lateness_us(),
        .uncertainty_us = @as(u32, accuracy.uncertainty_10us) * 10,
    };
    s.check("init", true, "channel={d} lateness_us={d} uncertainty_us={d} ppm={d} cpu_mhz={d} offset_direct_us={d} offset_chained_us={d} stage_lead_us={d} open_lead_us={d} close_latency_us={d}", .{
        channel,                                limits.lateness_us,                    limits.uncertainty_us,        accuracy.ppm,                 cycles_per_us,
        portable.timed_launch_offset_us(false), portable.timed_launch_offset_us(true), portable.timed_stage_lead_us, portable.window_open_lead_us, portable.window_close_latency_us,
    });
    if (!try idle_usable(s)) return;
    std.log.info("Waiting for the nRF52840 reference", .{});
    _ = try s.start(&.{.{ .sequence = 0, .delay_us = first_us }}, 120_000_000);
    try s.fetch_log();
    // One frame or log entry that got lost is not the driver's failure.
    s.judge("peer", .of(false, s.find(.sent, 0) != null and s.reference(0) != null), "entries={d}", .{s.logged});
    if (measuring) {
        root.measure(s, limits);
        return s.finish();
    }
    if (gaps) {
        try root.run_cases(s, limits);
        return s.finish();
    }

    try launches(s, limits);
    try ramp_stop_frames(s, limits);
    try ramp_stop_energy(s);
    try window_edges(s);
    try missed_counter(s);
    try queue_receiving(s);
    for (std.enums.values(verdict.AckCase)) |case| try ack_case(s, case);
    for (window_cases) |case| try window_case(s, case);
    try window_end_rejected(s);
    try tx_after_sleep(s);
    try s.finish();
}

/// Reads the idle channel. Nothing sends before the first plan.
noinline fn idle_usable(s: *Session) !bool {
    var peaks: [verdict.Idle.scans]i8 = undefined;
    for (&peaks) |*peak| peak.* = try s.radio.energy_scan_blocking(channel, 128, 20_000, null);
    const idle: verdict.Idle = .of(&peaks);
    s.idle = idle;
    print("RESULT {s} idle scans={d} min_dbm={d} median_dbm={d} max_dbm={d} distinct={d} limit_dbm={d} usable={}", .{ label(), peaks.len, idle.min, idle.median, idle.max, idle.distinct, verdict.Idle.limit_dbm, idle.usable() });
    if (!idle.usable()) s.judge("idle", .no_verdict, "the idle channel reads too strong or stuck: reset the board and repeat this run", .{});
    return idle.usable();
}

/// Also after a start that failed, when `s.radio` has no value: the driver
/// itself takes these calls in any state.
fn retire(s: *Session) void {
    const radio = device.ieee802154_radio();
    radio.disable() catch |err| s.abandoned("disable", err);
    while (bench.poll_with_fault_log(radio)) |_| {}
    device.deinit() catch |err| s.abandoned("deinit", err);
}

pub const Session = struct {
    radio: Radio = undefined,
    tally: verdict.Tally = .{ .measuring = measuring },
    idle: ?verdict.Idle = null,
    sequence: u8 = 0,
    plan: protocol.Plan = .init(0, &.{}),
    /// End of the plan command's SFD, on this clock.
    epoch: u64 = 0,
    connected: bool = false,

    /// Room for the longest plan and a few frames delivered twice.
    references: [48]Reference = undefined,
    heard: usize = 0,
    aborted: usize = 0,
    tx: ?Tx = null,
    page: ?protocol.Entries = null,
    /// Log pages delivered, repeats included.
    pages: u32 = 0,
    /// The last part of a captured frame, for an image that asks for one.
    part: if (gaps) ?protocol.Capture else void = if (gaps) null else {},

    log: [protocol.log_capacity]protocol.Entry = undefined,
    logged: usize = 0,

    const Reference = struct { sequence: u8, ack_sent: bool, at_us: ?u64 };
    pub const Tx = struct { status: Radio.TxStatus, at_us: u64, counter: ?u32 };

    pub fn check(self: *Session, name: []const u8, ok: bool, comptime fmt: []const u8, args: anytype) void {
        self.judge(name, if (ok) .pass else .fail, fmt, args);
    }

    pub fn judge(self: *Session, name: []const u8, measured: Verdict, comptime fmt: []const u8, args: anytype) void {
        const unmet = self.tally.unmet;
        print_check(name, self.tally.count(measured), fmt, args);
        self.name_unmet(unmet, name, fmt, args);
    }

    /// Count the criterion of a row that has its own output format.
    pub fn note(self: *Session, name: []const u8, criterion: Verdict, comptime fmt: []const u8, args: anytype) void {
        const unmet = self.tally.unmet;
        self.tally.note_criterion(criterion);
        self.name_unmet(unmet, name, fmt, args);
    }

    /// A measuring image demotes its checks, so their lines do not show which
    /// criteria the count in the END line stands for.
    fn name_unmet(self: *const Session, before: u16, name: []const u8, comptime fmt: []const u8, args: anytype) void {
        if (!measuring) return;
        if (self.tally.unmet != before) print("UNMET {s} {s} " ++ fmt, .{ label(), name } ++ args);
    }

    /// Check that a stack was large enough. After its last use.
    pub fn judge_stack(self: *Session, name: []const u8, stack: verdict.Stack) void {
        const unmet = self.tally.unmet;
        print_check(name, self.tally.count_stack(stack), "free={d} of={d} margin={d}", .{ stack.free, stack.size, verdict.Stack.margin });
        self.name_unmet(unmet, name, "free={d}", .{stack.free});
    }

    /// A part of the run ended with an error.
    pub fn abandoned(self: *Session, name: []const u8, err: anyerror) void {
        const unmet = self.tally.unmet;
        print_check(name, self.tally.abandon(err), "error={s}", .{@errorName(err)});
        self.name_unmet(unmet, name, "error={s}", .{@errorName(err)});
    }

    fn print_check(name: []const u8, counted: Verdict, comptime fmt: []const u8, args: anytype) void {
        print("SELFTEST {s} {s} {s} " ++ fmt, .{ label(), name, counted.text() } ++ args);
    }

    /// The run's result in the END line.
    fn result(self: *const Session) []const u8 {
        return verdict.Idle.result(self.idle, self.tally);
    }

    pub fn now(self: *Session) u64 {
        return self.radio.now_us();
    }

    pub fn poll(self: *Session) !void {
        while (bench.poll_with_fault_log(self.radio)) |event| try self.handle(event);
    }

    /// Before the next `poll`, which takes the frame's buffer back.
    pub fn handle(self: *Session, event: Radio.Event) !void {
        switch (event) {
            .rx => |rx| {
                if (protocol.decode_entries(rx.bytes)) |entries| {
                    self.page = entries;
                    self.pages +%= 1;
                } else if (protocol.decode_reference(rx.bytes, self.plan.token)) |sequence| {
                    if (self.heard == self.references.len) return error.TooManyFrames;
                    self.references[self.heard] = .{ .sequence = sequence, .ack_sent = rx.ack_sent, .at_us = rx.timestamp_us };
                    self.heard += 1;
                } else if (gaps) {
                    if (protocol.decode_capture(rx.bytes)) |part| self.part = part else root.receive_frame(rx);
                }
            },
            .rx_error => |err| if (err == .aborted) {
                self.aborted += 1;
            },
            .tx_done => |done| self.tx = .{
                .status = done.status,
                .at_us = done.timestamp_us orelse 0,
                .counter = if (done.sent_header) |header| std.mem.readInt(u32, header[10..14], .little) else null,
            },
            .fault => return error.HardwareFault,
            else => {},
        }
    }

    pub fn wait_until(self: *Session, at_us: u64) !void {
        while (self.now() < at_us) try self.poll();
    }

    /// Call the radio, and again while it is Busy with an ACK, an unread result
    /// or a frame that it is receiving. A peer that misses the ACKs sends a
    /// page of its log four times, which takes about 19 ms.
    fn retry(self: *Session, comptime call: []const u8, args: anytype) !void {
        const begin = self.now();
        const pages = self.pages;
        var busy: u32 = 0;
        var longest_us: u64 = 0;
        var pass = begin;
        while (true) {
            return @call(.auto, @field(Radio, call), .{self.radio} ++ args) catch |err| {
                if (err != error.Busy) return err;
                busy += 1;
                const at = self.now();
                longest_us = @max(longest_us, at - pass);
                pass = at;
                if (at - begin >= retry_limit_us) {
                    const driver = device.bench_occupancy();
                    print("RESULT {s} busy call={s} waited_us={d} busy={d} longest_pass_us={d} pages={d} now_us={d} phase={s} owned={} sfd_us={?d} terminal={s} terminal_us={d} tx_dma_live={} tx_credit={?d}", .{
                        label(),            call,                at - begin,                                                  busy,
                        longest_us,         self.pages -% pages, at,                                                          @tagName(driver.phase),
                        driver.owned,       driver.sfd_us,       if (driver.terminal_role) |role| @tagName(role) else "none", driver.terminal_us,
                        driver.tx_dma_live, driver.tx_credit,
                    });
                    return err;
                }
                try self.poll();
                continue;
            };
        }
    }

    pub fn submit(self: *Session, request: *const Radio.TxRequest) !void {
        self.tx = null;
        try self.retry("transmit", .{request});
    }

    pub fn listen(self: *Session) !void {
        try self.listen_on(channel);
    }

    pub fn listen_on(self: *Session, on: u8) !void {
        try self.retry("receive", .{on});
    }

    pub fn await_tx(self: *Session, deadline_us: u64) !Tx {
        while (self.tx == null and self.now() < deadline_us) try self.poll();
        return self.tx orelse error.NoTxDone;
    }

    /// Null without an ACK.
    pub fn command(self: *Session, value: *const protocol.Command, commands: *verdict.Unanswered) !?Tx {
        var buffer: [protocol.max_frame_len]u8 = undefined;
        self.sequence +%= 1;
        const bytes = protocol.encode_command(&buffer, self.sequence, value);
        try self.submit(&.{ .bytes = bytes, .channel = channel, .csma_ca = false, .max_frame_retries = 0 });
        const tx = try self.await_tx(self.now() + 50_000);
        if (tx.status == .acked) return tx;
        commands.add(tx.status == .no_ack);
        return null;
    }

    /// Run a plan on the peer. Returns with idle RX on channel 25.
    pub fn start(self: *Session, steps: []const protocol.Step, patience_us: u64) !u64 {
        try self.radio.set_rx_on_when_idle(true);
        try self.listen();
        const deadline = self.now() + patience_us;
        var commands: verdict.Unanswered = .{};
        while (self.now() < deadline) {
            // A new token each time: the peer may have run a plan whose ACK was lost.
            self.plan = .init(self.plan.token +% 1, steps);
            self.heard = 0;
            self.aborted = 0;
            self.logged = 0;
            if (try self.command(&.{ .plan = self.plan }, &commands)) |tx| {
                self.epoch = tx.at_us;
                return tx.at_us;
            }
            bench.pause_ms(20);
        }
        return commands.reason();
    }

    /// Start an attempt at a case. False if the peer is lost: the case then
    /// judges what it has measured and returns `tally.end_case()`.
    pub fn start_attempt(self: *Session, steps: []const protocol.Step) !bool {
        _ = self.start(steps, 5_000_000) catch |err| {
            try self.tally.lose(err);
            return false;
        };
        return true;
    }

    /// Read the log of an attempt. If the peer is lost, what the driver itself
    /// reported in the attempt still counts, and `tally.lost` ends the case.
    pub fn fetch_attempt(self: *Session) !void {
        self.fetch_log() catch |err| try self.tally.lose(err);
    }

    /// Wait for the plan's end and read the peer's log.
    pub fn fetch_log(self: *Session) !void {
        try self.radio.set_rx_on_when_idle(true);
        try self.listen();
        try self.wait_until(self.epoch + self.plan.duration_us() + step_us);
        var total: ?u8 = null;
        self.logged = 0;
        var tries: usize = 0;
        var commands: verdict.Unanswered = .{};
        while (total == null or self.logged < total.?) : (tries += 1) {
            if (tries == 60) return switch (commands.reason()) {
                error.NoPeer => error.NoPeerLog,
                error.NotSent => |err| err,
            };
            self.page = null;
            if (try self.command(&.{ .query = .{ .token = self.plan.token, .first = @intCast(self.logged) } }, &commands) == null) {
                bench.pause_ms(5);
                continue;
            }
            const deadline = self.now() + 50_000;
            while (self.page == null and self.now() < deadline) try self.poll();
            const page = self.page orelse continue;
            if (page.token != self.plan.token or page.first != self.logged) continue;
            @memcpy(self.log[self.logged..][0..page.len], page.items[0..page.len]);
            self.logged += page.len;
            total = page.total;
        }
    }

    fn finish(self: *Session) !void {
        try self.radio.set_rx_on_when_idle(true);
        const tally = &self.tally;
        var commands: verdict.Unanswered = .{};
        for (0..50) |_| {
            if (try self.command(&.{ .finish = .{ .passed = tally.passed, .failed = tally.failed, .undecided = tally.undecided } }, &commands) != null) return;
            bench.pause_ms(20);
        }
        return commands.reason();
    }

    pub fn reference(self: *const Session, sequence: u8) ?Reference {
        for (self.references[0..self.heard]) |item| if (item.sequence == sequence) return item;
        return null;
    }

    /// How often the driver delivered this plan's frame `sequence`.
    pub fn deliveries(self: *const Session, sequence: u8) usize {
        var count: usize = 0;
        for (self.references[0..self.heard]) |item| count += @intFromBool(item.sequence == sequence);
        return count;
    }

    pub fn find(self: *const Session, kind: protocol.Kind, sequence: u8) ?protocol.Entry {
        for (self.log[0..self.logged]) |entry| if (entry.kind == kind and entry.sequence == sequence) return entry;
        return null;
    }

    /// Bracket the SFD of reference `sequence`, expected at `expected_us`.
    /// Null unless that very frame arrived.
    pub fn anchor(self: *Session, sequence: u8, expected_us: u64) !?Span {
        try self.wait_until(expected_us - 150);
        const latch = device.bench_bracket_sfd_ticks(true, 1_000) orelse return null;
        try self.wait_until(to_us(latch.upper) + 1_000);
        return if (self.reference(sequence) != null) to_span(latch) else null;
    }
};

fn to_span(ticks: portable.TickSpan) Span {
    return .{ .lower = std.math.lossyCast(i64, ticks.lower), .upper = std.math.lossyCast(i64, ticks.upper) };
}

fn to_us(ticks: u64) u64 {
    return ticks / verdict.ticks_per_us;
}

pub fn middle_us(span: Span) u64 {
    return to_us(@intCast(@divFloor(span.lower + span.upper, 2)));
}

/// Version 2 data frame, ENC-MIC-32, key ID mode 1. The driver writes the counter.
fn secured_frame(sequence: u8) [21]u8 {
    var bytes: [21]u8 = @splat(0);
    bytes[0..10].* = .{ 0x49, 0xa8, sequence, @truncate(protocol.pan), protocol.pan >> 8, protocol.peer, 0, protocol.dut, 0, 0x0d };
    bytes[14] = 1;
    bytes[15..17].* = .{ 'T', 'L' };
    return bytes;
}

pub const mode_names = [2][]const u8{ "direct", "chained" };

/// What a launch mode collects.
const Mode = struct {
    chained: bool,
    sfd: verdict.Launches,
    samples: verdict.Replacement = .{ .wanted = verdict.Launches.capacity },
    command: verdict.Overflows,
    armed: verdict.Armed = .{ .strict = shared, .coexistence = shared },
    outcomes: std.EnumArray(Outcome, u32) = .initFill(0),
    /// Overflow to the DUT's own SFD latch.
    ramp: verdict.Range = .{},
    /// Widest bracket of a frame before or after a launch.
    anchor_max: i64 = 0,
    /// Widest bracket of the DUT's TX SFD.
    own_max: i64 = 0,
    delay_min_us: u32 = std.math.maxInt(u32),

    fn init(limits: verdict.Limits, chained: bool) Mode {
        return .{
            .chained = chained,
            .sfd = .{ .limits = limits, .chained = chained },
            .command = .{ .lateness_us = limits.lateness_us },
        };
    }

    /// An armed launch's own numbers, whether or not its batch is used.
    fn add(self: *Mode, launched: *const Launched) ?Span {
        self.armed.add(launched.is_armed(), launched.status());
        const record = &(launched.record orelse return null);
        if (record.outcome) |outcome| self.outcomes.getPtr(outcome).* += 1;
        if (record.outcome != .armed) return null;
        self.delay_min_us = @min(self.delay_min_us, record.delay_us);
        const overflow = overflow_of(record) orelse return null;
        self.command.add(record.tick, overflow);
        return overflow;
    }

    fn report(self: *Mode, s: *Session, name: []const u8, retakes: verdict.Retakes) void {
        const sfd = &self.sfd;
        const command = &self.command;
        const offset = @as(i64, portable.timed_launch_offset_us(self.chained)) * verdict.ticks_per_us;
        print("RESULT {s} launch_{s} own_min={f} own_max={f} link_min={f} link_max={f} overflow_to_sfd_min={f} overflow_to_sfd_max={f}", .{
            label(),                        name,
            Us{ .ticks = sfd.own.min() },   Us{ .ticks = sfd.own.max() },
            Us{ .ticks = sfd.link.min() },  Us{ .ticks = sfd.link.max() },
            Us{ .ticks = self.ramp.min() }, Us{ .ticks = self.ramp.max() },
        });
        // The offset is the lowest time that the launch tick can be before the
        // SFD, rounded down.
        print("RESULT {s} launch_{s} offset_us={d} tick_to_sfd_min={f} tick_to_sfd_median={f} tick_to_sfd_max={f}", .{
            label(),                                                    name,
            portable.timed_launch_offset_us(self.chained),              Us{ .ticks = offset + sfd.air.min() },
            Us{ .ticks = offset + @divFloor(sfd.median_doubled(), 2) }, Us{ .ticks = offset + sfd.air.max() },
        });
        const outcomes = &self.outcomes;
        s.judge(case_name("launch", name, "armed"), self.armed.verdict(), "submitted={d} lost={d} sent={d} busy={d} coex_break={d} wrong={d} skew_clear={d} skew_stopped={d} skew_fault={d} refused={d} unmade={d}", .{
            self.armed.submitted,      self.armed.lost,
            self.armed.sent,           self.armed.busy,
            self.armed.coex_break,     self.armed.wrong,
            outcomes.get(.skew_clear), outcomes.get(.skew_stopped),
            outcomes.get(.skew_fault), outcomes.get(.refused) + outcomes.get(.refused_fault),
            self.armed.unmade,
        });
        const armed = self.armed.submitted - self.armed.lost;
        s.judge(case_name("launch", name, "command"), command.verdict(armed), "measured={d}/{d} outside={d} wide={d} overflow_min={f} overflow_max={f} limit_us={d} delay_min_us={d}", .{
            command.measured, armed, command.outside, command.unmeasured, Us{ .ticks = command.range.min() }, Us{ .ticks = command.range.max() }, command.lateness_us, self.delay_min_us,
        });
        const causes = &sfd.causes;
        const receiver = if (shared) self.samples.result(.of(sfd.outside != 0, true)) else sfd.verdict();
        s.judge(case_name("launch", name, "receiver"), receiver, "measured={d} outside={d} no_anchor={d} not_sent={d} not_heard={d} no_reference={d} drift={d} wide={d} sfd_min={f} sfd_max={f} anchor_max={f} own_sfd_max={f}" ++
            (if (shared) " attempts={d} complete_log_readings={d}/{d} taken={d} unexplained={d}/{d} contradictions={d}" else " repeated_batches={d}"), .{
            sfd.measured,                   sfd.outside,
            causes.get(.no_anchor),         causes.get(.not_sent),
            causes.get(.not_heard),         causes.get(.no_reference),
            causes.get(.drift),             causes.get(.wide),
            Us{ .ticks = sfd.air.min() },   Us{ .ticks = sfd.air.max() },
            Us{ .ticks = self.anchor_max }, Us{ .ticks = self.own_max },
        } ++ (if (shared) .{ self.samples.attempts, self.samples.readings, self.samples.wanted, self.samples.taken, self.samples.unexplained, self.samples.allowed_losses(), self.samples.contradictions } else .{retakes.total}));
        const middle = sfd.median_doubled();
        const median = if (shared)
            self.samples.result(sfd.judge_median(self.samples.is_covered()))
        else
            sfd.median_verdict();
        s.judge(case_name("launch", name, "median"), median, "sfd={f} limit_us={d}", .{ Us{ .ticks = @divFloor(middle, 2) }, sfd.limits.lateness_us });
        const contract = if (shared)
            self.samples.result(.of(sfd.contract.broken != 0, sfd.contract.undecided == 0 and sfd.contract.measured == sfd.measured))
        else
            sfd.contract_verdict();
        s.judge(case_name("launch", name, "contract"), contract, "measured={d} beyond={d} undecided={d} contradictions={d} antenna_min={f} antenna_max={f} earliest_us=-{d} latest_us={d}", .{
            sfd.contract.measured,            sfd.contract.broken,
            sfd.contract.undecided,           sfd.contradictions,
            Us{ .ticks = sfd.antenna.min() }, Us{ .ticks = sfd.antenna.max() },
            sfd.limits.uncertainty_us,        sfd.limits.lateness_us + sfd.limits.uncertainty_us,
        });
    }
};

pub const frame_slack_us = verdict.frame_slack_us;
pub const shr_us = verdict.shr_us;
pub const break_lead_us = verdict.break_lead_us(portable.rx_hold_us);

pub fn air_after_sfd_us(len: usize) u32 {
    return @intCast((1 + len + protocol.fcs_len) * 32);
}

/// Another protocol shares the radio of this image.
const shared = @hasDecl(root, "partner");

pub fn coex_losses() verdict.Losses {
    if (!shared) return .{};
    const counts = device.coex_grant_counts();
    comptime std.debug.assert(counts.latches.len == verdict.Losses.kinds);
    return .{ .latches = counts.latches, .hardware = counts.hardware };
}

/// What the driver and the MAC say of one launch, from just before its frame
/// is submitted.
pub const Watch = struct {
    before: verdict.Losses,

    pub fn begin() Watch {
        _ = device.bench_take_launch();
        _ = device.bench_take_tx_abort();
        return .{ .before = coex_losses() };
    }

    pub fn end(self: Watch, tx: Session.Tx) Launched {
        return .{
            .tx = tx,
            .record = device.bench_take_launch(),
            .abort = device.bench_take_tx_abort(),
            .losses = coex_losses().since(self.before),
        };
    }
};

pub const Launched = struct {
    tx: Session.Tx,
    record: ?Record,
    /// The MAC's reason for the TX abort, if there was one.
    abort: ?u8,
    losses: verdict.Losses,

    /// A line for a launch without a hold that did not end `sent`. It is not
    /// printed again at the end: the counts are.
    pub fn report_unsent(self: *const Launched, case: []const u8) void {
        if (self.tx.status == .sent) return;
        const outcome = if (self.record) |record| record.outcome else null;
        std.log.info("UNSENT {s} case={s} status={s} outcome={s} abort={?d} coex_losses={f}", .{
            label(), case, @tagName(self.tx.status), if (outcome) |value| @tagName(value) else "none", self.abort, self.losses,
        });
    }

    pub fn is_armed(self: *const Launched) bool {
        return if (self.record) |record| record.outcome == .armed else false;
    }

    fn is_cut_short(self: *const Launched) bool {
        const record = self.record orelse return false;
        return if (record.held) |held| held.cut_short else false;
    }

    pub fn status(self: *const Launched) verdict.Armed.Status {
        return .of(self.tx.status, self.abort, shared);
    }
};

/// Where TIMER0 overflowed on the radio clock. A launch that was held counted
/// CPU cycles, the others read TIMER0's count.
fn overflow_of(record: *const Record) ?Span {
    if (record.held) |held| {
        const clock = held.clock orelse return null;
        return verdict.cycles_on_clock(held.overflow.?, .{ .cycles = clock.cycles, .ticks = clock.ticks }, cycles_per_us);
    }
    const counts = &record.counts;
    const started = verdict.start_from_counts(&counts.clocks, counts.values[0..counts.len]) orelse return null;
    return started.plus(.at(@as(i64, record.delay_us) * verdict.ticks_per_us));
}

/// Launches between the reference frames of one plan.
const Batch = struct {
    const references = 17;
    const plan: protocol.Step = .{ .sequence = 0, .count = references, .delay_us = first_us, .spacing_us = step_us };
    const Trial = struct { tx_at: u64, own: ?Span, launched: Launched };

    anchors: [references]?Span = @splat(null),
    trials: [references - 1]?Trial = @splat(null),
    /// A missing reference with a recorded RX break that can have lost it.
    anchor_break: [references]bool = @splat(false),

    /// Launch between the frames of `plan`, which the peer has started.
    fn run(batch: *Batch, s: *Session) !void {
        batch.* = .{};
        // A first turn of the loop from a cold cache would widen a bracket.
        _ = device.bench_bracket_sfd_ticks(true, 20);
        var expected = s.epoch + first_us;
        for (&batch.anchors, 0..) |*anchor, i| {
            if (shared) {
                try s.wait_until(expected - break_lead_us);
                const before = coex_losses();
                try s.wait_until(expected - frame_slack_us);
                const latch = device.bench_bracket_sfd_ticks(true, 2 * frame_slack_us);
                try s.wait_until(expected + air_after_sfd_us(plan.len) + frame_slack_us);
                var losses = coex_losses().since(before);
                if (latch) |span| {
                    try s.wait_until(to_us(span.upper) + 1_000);
                    if (s.reference(@intCast(i)) != null) anchor.* = to_span(span);
                }
                // Both adjacent launches may need this same missing reference.
                // They share its evidence, not separate claims on the counter.
                batch.anchor_break[i] = s.reference(@intCast(i)) == null and
                    losses.claim(@backingInt(portable.CoexLoss.data));
            } else {
                anchor.* = try s.anchor(@intCast(i), expected);
            }
            const sfd = middle_us(anchor.* orelse {
                expected += step_us;
                continue;
            });
            expected = sfd + step_us;
            if (i == batch.trials.len) break;
            const chained = i % 2 == 1;
            const bytes = protocol.encode_launch(launch_base + @as(u8, @intCast(i)));
            const tx_at = sfd + step_us / 2;
            var watch: Watch = .begin();
            try s.submit(&.{ .bytes = &bytes, .channel = channel, .csma_ca = chained, .max_frame_retries = 0, .tx_at_us = tx_at });
            if (shared) {
                try s.wait_until(tx_at - portable.timed_launch_offset_us(chained) - frame_slack_us);
                watch.before = coex_losses();
            }
            // The DUT latches its own SFD about 40 us before `tx_at`.
            try s.wait_until(tx_at - 100);
            const own = device.bench_bracket_sfd_ticks(false, 1_000);
            const tx = try s.await_tx(tx_at + 4_000);
            batch.trials[i] = .{ .tx_at = tx_at, .own = if (own) |ticks| to_span(ticks) else null, .launched = watch.end(tx) };
        }
    }

    fn widest(self: *const Batch) i64 {
        var width: i64 = 0;
        for (self.anchors) |anchor| if (anchor) |span| {
            width = @max(width, span.width());
        };
        return width;
    }

    fn sample(self: *const Batch, s: *const Session, index: usize, launched: ?*const Launched, launch_reading: verdict.FrameEvidence.State, invalid_reading: bool) verdict.Replacement.Sample {
        var frames: [3]verdict.FrameEvidence = undefined;
        var contradiction = invalid_reading;
        for (index..index + 2, frames[0..2]) |i, *frame| {
            const seq: u8 = @intCast(i);
            const sent = s.find(.sent, seq) != null;
            contradiction = contradiction or s.find(.send_failed, seq) != null;
            frame.* = .reference(sent, s.reference(seq) != null, self.anchors[i] != null, self.anchor_break[i]);
        }
        const heard = s.find(.heard, launch_base + @as(u8, @intCast(index))) != null;
        if (launched) |tx| {
            const status = tx.status();
            contradiction = contradiction or !tx.is_armed() or status == .other or (heard and !status.can_be_heard());
            var losses = tx.losses;
            frames[2] = if (status != .sent)
                .{ .state = .missing, .arbiter_loss = status.is_arbitrated() and !heard }
            else if (heard)
                .{ .state = launch_reading }
            else if (s.tally.lost != null)
                .{ .state = .unknown }
            else
                .{ .state = .missing, .arbiter_loss = losses.claim(@backingInt(portable.CoexLoss.tx)) };
        } else {
            contradiction = contradiction or heard or self.anchors[index] != null;
            // Without the leading reference there was no launch to hear.
            frames[2] = .{ .state = .present };
        }
        const result = verdict.sample_verdict(contradiction, s.tally.lost == null, &frames);
        if (result == .unexplained or result == .contradiction)
            std.log.info("LOST {s} slot={d} sample={t} launched={} heard={} before={t}/{} after={t}/{} launch={t}/{}", .{
                label(),         index,                  result,          launched != null,       heard, frames[0].state, frames[0].arbiter_loss,
                frames[1].state, frames[1].arbiter_loss, frames[2].state, frames[2].arbiter_loss,
            });
        return result;
    }

    /// The peer's capture of launch `index` on this clock.
    fn map(self: *const Batch, s: *const Session, index: usize) union(enum) { air: Span, unmeasured: verdict.Launches.Cause } {
        const low = self.anchors[index] orelse return .{ .unmeasured = .no_anchor };
        const high = self.anchors[index + 1] orelse return .{ .unmeasured = .no_anchor };
        const heard = s.find(.heard, launch_base + @as(u8, @intCast(index))) orelse return .{ .unmeasured = .not_heard };
        const first = s.find(.sent, @intCast(index)) orelse return .{ .unmeasured = .no_reference };
        const second = s.find(.sent, @intCast(index + 1)) orelse return .{ .unmeasured = .no_reference };
        const before: verdict.Anchor = .{ .peer_us = first.at_us, .local = low };
        const after: verdict.Anchor = .{ .peer_us = second.at_us, .local = high };
        if (!verdict.same_rate(before, after)) return .{ .unmeasured = .drift };
        return .{ .air = verdict.map_peer(before, after, heard.at_us) orelse return .{ .unmeasured = .drift } };
    }
};

/// The records of `launches`, which are too large for the main stack.
var launch_records: struct { batch: Batch, modes: [mode_names.len]Mode } = undefined;

/// A driver timestamp less the latch bracket of the same SFD.
const Stamps = struct {
    range: verdict.Range = .{},
    count: u32 = 0,

    fn add(self: *Stamps, stamp_us: u64, latch: Span) void {
        const stamp: i64 = @intCast(stamp_us * verdict.ticks_per_us);
        // The timestamp is a whole microsecond.
        self.range.add((Span{ .lower = stamp, .upper = stamp + verdict.ticks_per_us - 1 }).minus(latch));
        self.count += 1;
    }

    fn report(self: *const Stamps, name: []const u8) void {
        print("RESULT {s} sfd_timestamp_{s} n={d} after_latch_min={f} after_latch_max={f}", .{ label(), name, self.count, Us{ .ticks = self.range.min() }, Us{ .ticks = self.range.max() } });
    }
};

pub noinline fn launches(s: *Session, limits: verdict.Limits) !void {
    const batch = &launch_records.batch;
    const modes = &launch_records.modes;
    for (modes, [_]bool{ false, true }) |*mode, chained| mode.* = .init(limits, chained);
    var retakes: verdict.Retakes = .{};
    var rx_stamps: Stamps = .{};
    var tx_stamps: Stamps = .{};
    var used: usize = 0;
    var runs: usize = 0;
    while (s.tally.lost == null and
        (if (shared) modes[0].samples.more() or modes[1].samples.more() else used < repeats)) : (runs += 1)
    {
        if (!try s.start_attempt(&.{Batch.plan})) break;
        try batch.run(s);
        try s.fetch_attempt();
        for (batch.anchors, 0..) |anchor, i| if (anchor) |latch| {
            if (s.reference(@intCast(i)).?.at_us) |at_us| rx_stamps.add(at_us, latch);
        };
        // A repeated batch, or one without its log, leaves no receiver-side
        // measurement. What it shows of a wrong driver counts all the same.
        const repeated = !shared and (s.tally.lost != null or retakes.again(batch.widest()));
        for (&batch.trials, 0..) |*maybe, i| {
            const mode = &modes[i % 2];
            if (!repeated) for (batch.anchors[i..][0..2]) |anchor| if (anchor) |span| {
                mode.anchor_max = @max(mode.anchor_max, span.width());
            };
            const trial = &(maybe.* orelse {
                if (!repeated) mode.sfd.skip(.no_anchor);
                if (shared) mode.samples.record(batch.sample(s, i, null, .present, false));
                continue;
            });
            const overflow = mode.add(&trial.launched);
            if (measuring) if (trial.launched.record) |*record| root.report_launch(.{
                .batch = runs,
                .slot = i,
                .launched = &trial.launched,
                .record = record,
                .overflow = overflow,
                .heard = s.find(.heard, launch_base + @as(u8, @intCast(i))) != null,
            });
            trial.launched.report_unsent(mode_names[i % 2]);
            if (trial.launched.tx.status != .sent) {
                if (!repeated) mode.sfd.skip(.not_sent);
                if (shared) mode.samples.record(batch.sample(s, i, &trial.launched, .present, false));
                continue;
            }
            if (trial.own) |own| {
                mode.own_max = @max(mode.own_max, own.width());
                tx_stamps.add(trial.launched.tx.at_us, own);
                if (overflow) |at| mode.ramp.add(own.minus(at));
            }
            switch (batch.map(s, i)) {
                .air => |air| {
                    const reading: verdict.Launches.Launch = .{ .tx_at_us = trial.tx_at, .air = air, .overflow = overflow, .own = trial.own };
                    if (shared) {
                        const placement = mode.sfd.add_pair_reading(reading);
                        mode.samples.record(batch.sample(s, i, &trial.launched, placement, false));
                    } else {
                        mode.sfd.add(reading, repeated);
                    }
                },
                .unmeasured => |cause| {
                    if (!repeated) mode.sfd.skip(cause);
                    if (shared) mode.samples.record(batch.sample(s, i, &trial.launched, .present, cause == .drift));
                },
            }
        }
        used += @intFromBool(!repeated);
        // Its samples count as attempts without a reading, also at the bound.
        if (shared) s.tally.replace_incomplete_log();
    }
    for (modes, mode_names) |*mode, name| {
        mode.armed.unmade = if (shared)
            mode.samples.wanted -| mode.samples.attempts
        else
            @intCast((repeats - used) * (Batch.references - 1) / modes.len);
        mode.sfd.unmade = mode.armed.unmade;
        mode.report(s, name, retakes);
    }
    rx_stamps.report("rx");
    tx_stamps.report("tx");
    try s.tally.end_case();
}

var name_buffer: [48]u8 = undefined;

fn case_name(group: []const u8, mode: []const u8, line: []const u8) []const u8 {
    return std.fmt.bufPrint(&name_buffer, "{s}_{s}_{s}", .{ group, mode, line }) catch unreachable;
}

/// Launches of one rampstop batch, a step apart. The first slot stays empty.
const Slot = struct { mode: u1, hold_us: ?u32 };
/// Slots of each mode without a hold.
const controls_per_mode = 2;
const slots = [_]?Slot{
    null,
    .{ .mode = 0, .hold_us = null },
    .{ .mode = 0, .hold_us = 0 },
    .{ .mode = 0, .hold_us = 10 },
    .{ .mode = 0, .hold_us = 20 },
    .{ .mode = 0, .hold_us = 40 },
    .{ .mode = 0, .hold_us = 60 },
    .{ .mode = 0, .hold_us = null },
    .{ .mode = 1, .hold_us = null },
    .{ .mode = 1, .hold_us = 0 },
    .{ .mode = 1, .hold_us = 64 },
    .{ .mode = 1, .hold_us = 128 },
    .{ .mode = 1, .hold_us = 160 },
    .{ .mode = 1, .hold_us = 200 },
    .{ .mode = 1, .hold_us = 230 },
    .{ .mode = 1, .hold_us = null },
};

/// The launches of `launch_slots`, which are too large for the main stack.
var slot_results: [slots.len]?Launched = undefined;

/// Launch every slot's secured frame `offset_us` into its slot. The result
/// stands until the next call.
fn launch_slots(s: *Session, offset_us: u64) !*const [slots.len]?Launched {
    const results = &slot_results;
    results.* = @splat(null);
    for (slots, 0..) |maybe, i| {
        const slot = maybe orelse continue;
        const tx_at = slot_time(s, i) + offset_us;
        try s.wait_until(tx_at - 5_000);
        const bytes = secured_frame(launch_base + @as(u8, @intCast(i)));
        const watch: Watch = .begin();
        device.bench_hold_next_launch(slot.hold_us);
        try s.submit(&.{
            .bytes = &bytes,
            .channel = channel,
            .csma_ca = slot.mode == 1,
            .max_frame_retries = 0,
            .tx_at_us = tx_at,
            .security = .assign_counter,
        });
        results[i] = watch.end(try s.await_tx(tx_at + 4_000));
        if (slot.hold_us == null) results[i].?.report_unsent("rampstop");
    }
    device.bench_hold_next_launch(null);
    return results;
}

fn slot_time(s: *const Session, index: usize) u64 {
    return s.epoch + first_us + index * step_us;
}

/// What the driver reported for the launches of one mode.
const Stops = struct {
    holds: verdict.Holds = .{},
    outcome: ?Outcome = null,
    status: ?Radio.TxStatus = null,
    /// The launches without a hold.
    controls: verdict.Armed = .{ .strict = shared, .coexistence = shared },
    /// Launches whose overflow the bench has to place.
    planned: u32 = 0,
    command: verdict.Overflows,
    /// TIMER0's run from its start to its overflow, less the delay.
    run: verdict.Range = .{},

    /// Arbitration can end a held launch before the skew check's STOP can
    /// matter: then only its overflow counts.
    fn add(self: *Stops, launched: *const Launched, is_held: bool) void {
        const record = &(launched.record orelse {
            if (is_held) self.add_held(launched, null) else self.controls.add(false, .other);
            return;
        });
        const outcome = record.outcome;
        if (!is_held) {
            self.controls.add(launched.is_armed(), launched.status());
        } else if (!launched.status().is_arbitrated()) self.add_held(launched, outcome);
        if (!is_held and !launched.is_armed()) return;
        self.planned += 1;
        const overflow = overflow_of(record) orelse return;
        self.command.add(record.tick, overflow);
        if (record.held) |held| self.run.add(verdict.run_error(held.start, held.overflow.?, record.delay_us, cycles_per_us));
    }

    fn add_held(self: *Stops, launched: *const Launched, outcome: ?Outcome) void {
        const right = outcome == .skew_stopped and launched.tx.status == .missed and launched.tx.counter != null;
        self.holds.add(launched.is_cut_short(), right);
        if (right or launched.is_cut_short()) return;
        self.outcome = outcome;
        self.status = launched.tx.status;
    }

    fn report(self: *const Stops, s: *Session, mode: []const u8, complete: bool) void {
        s.judge(case_name("rampstop", mode, "armed"), self.controls.verdict(), "submitted={d} lost={d} sent={d} busy={d} coex_break={d} wrong={d} unmade={d}", .{ self.controls.submitted, self.controls.lost, self.controls.sent, self.controls.busy, self.controls.coex_break, self.controls.wrong, self.controls.unmade });
        s.judge(case_name("rampstop", mode, "result"), self.holds.verdict(self.holds.wrong != 0, complete), "held={d} wrong={d} cut_short={d} last_wrong_outcome={s} last_wrong_status={s}", .{
            self.holds.held,                                           self.holds.wrong,                                       self.holds.cut_short,
            if (self.outcome) |outcome| @tagName(outcome) else "none", if (self.status) |status| @tagName(status) else "none",
        });
        const command = &self.command;
        s.judge(case_name("rampstop", mode, "command"), command.verdict(self.planned), "measured={d}/{d} outside={d} wide={d} overflow_min={f} overflow_max={f} limit_us={d}", .{
            command.measured, self.planned, command.outside, command.unmeasured, Us{ .ticks = command.range.min() }, Us{ .ticks = command.range.max() }, command.lateness_us,
        });
        // No verdict: the prescaler can cut the first count, and the brackets
        // are too wide to bound that.
        print("RESULT {s} rampstop_{s} timer0_run_less_delay_min={f} timer0_run_less_delay_max={f}", .{ label(), mode, Us{ .ticks = self.run.min() }, Us{ .ticks = self.run.max() } });
    }
};

/// Every control went on air, and every hold was a whole one that arbitration
/// did not end before the skew check's STOP could matter.
fn slots_usable(results: *const [slots.len]?Launched) bool {
    for (slots, results) |maybe, *result| {
        const slot = maybe orelse continue;
        const launched = &(result.* orelse return false);
        if (launched.is_cut_short()) return false;
        const status = launched.status();
        if (slot.hold_us == null and status != .sent) return false;
        if (status.is_arbitrated()) return false;
    }
    return true;
}

pub noinline fn ramp_stop_frames(s: *Session, limits: verdict.Limits) !void {
    var stops: [2]Stops = @splat(.{ .command = .{ .lateness_us = limits.lateness_us } });
    var leaked = [2]u32{ 0, 0 };
    var batches: u32 = 0;
    var attempts: u32 = 0;
    while (s.tally.lost == null and batches < repeats and attempts < repeats * 3) : (attempts += 1) {
        // The one planned frame shows that the peer ran this plan.
        if (!try s.start_attempt(&.{.{ .sequence = 0, .delay_us = first_us + slots.len * step_us }})) break;
        const results = try launch_slots(s, 0);
        try s.fetch_attempt();
        var controls = s.tally.lost == null and slots_usable(results);
        for (slots, 0..) |maybe, i| {
            const slot = maybe orelse continue;
            const heard = s.find(.heard, launch_base + @as(u8, @intCast(i))) != null;
            // What the driver did counts in every batch.
            stops[slot.mode].add(&results[i].?, slot.hold_us != null);
            if (slot.hold_us == null) {
                controls = controls and heard;
            } else leaked[slot.mode] += @intFromBool(heard and !results[i].?.is_cut_short());
        }
        if (controls) batches += 1;
    }
    for (&stops, leaked, mode_names) |*stop, frames, name| {
        if (s.tally.lost != null) stop.controls.unmade = (repeats - batches) * controls_per_mode;
        stop.report(s, name, batches == repeats);
        s.judge(case_name("rampstop", name, "frames"), stop.holds.verdict(frames != 0, batches == repeats), "batches={d}/{d} attempts={d} frames_on_air={d}", .{ batches, repeats, attempts, frames });
    }
    try s.tally.end_case();
}

pub noinline fn ramp_stop_energy(s: *Session) !void {
    const scan_us = 2_560;
    const offset_us = 1_200;
    var peaks: [slots.len][repeats]i8 = undefined;
    var batches: usize = 0;
    var attempts: u32 = 0;
    var cut_short = [2]u32{ 0, 0 };
    while (s.tally.lost == null and batches < repeats and attempts < repeats * 3) : (attempts += 1) {
        if (!try s.start_attempt(&.{.{ .kind = .scan, .sequence = 0, .count = slots.len, .delay_us = first_us, .spacing_us = step_us, .duration_us = scan_us }})) break;
        const results = try launch_slots(s, offset_us);
        try s.fetch_attempt();
        for (slots, results) |slot, *result| {
            if (result.*) |*launched| cut_short[slot.?.mode] += @intFromBool(launched.is_cut_short());
        }
        if (!slots_usable(results)) continue;
        const covered = for (0..slots.len) |i| {
            const scan = s.find(.scan, @intCast(i)) orelse break false;
            // From before the earliest command to after a frame's last symbol.
            const sfd = first_us + i * step_us + offset_us;
            if (scan.at_us + 100 > sfd - portable.timed_launch_offset_us(true) or sfd + 800 > scan.at_us + scan_us) break false;
            peaks[i][batches] = scan.dbm;
        } else true;
        if (covered) batches += 1;
    }
    for (mode_names, 0..) |name, mode| {
        if (batches < repeats) {
            s.judge(case_name("rampstop", name, "energy"), .no_verdict, "batches={d}/{d} attempts={d} cut_short={d}", .{ batches, repeats, attempts, cut_short[mode] });
            continue;
        }
        var idle = peaks[0];
        var controls: [2 * repeats]i8 = undefined;
        var filled: usize = 0;
        for (slots, peaks) |maybe, values| {
            const slot = maybe orelse continue;
            if (slot.mode != mode or slot.hold_us != null) continue;
            @memcpy(controls[filled..][0..repeats], &values);
            filled += repeats;
        }
        const energy: verdict.Energy = .{ .idle = verdict.median(&idle), .control = verdict.median(controls[0..filled]) };
        var emitted: u32 = 0;
        var unclear: u32 = 0;
        for (slots, peaks) |maybe, values| {
            const slot = maybe orelse continue;
            const hold_us = slot.hold_us orelse continue;
            if (slot.mode != mode) continue;
            var sorted = values;
            const silent = energy.judge(&values);
            emitted += @intFromBool(silent == .fail);
            unclear += @intFromBool(silent == .no_verdict);
            s.note("rampstop", silent, "mode={s} hold_us={d}", .{ name, hold_us });
            print("RESULT {s} rampstop_{s} hold_us={d} median_dbm={d} min_dbm={d} max_dbm={d} silent={s}", .{
                label(), name, hold_us, verdict.median(&sorted), sorted[0], sorted[repeats - 1], (if (measuring) silent.demoted() else silent).text(),
            });
        }
        s.judge(case_name("rampstop", name, "energy"), .of(emitted != 0, unclear == 0 and cut_short[mode] == 0), "idle_dbm={d} control_dbm={d} threshold_dbm={d} holds_on_air={d} holds_unclear={d} attempts={d}", .{
            energy.idle, energy.control, energy.threshold(), emitted, unclear, attempts,
        });
    }
    try s.tally.end_case();
}

noinline fn window_edges(s: *Session) !void {
    const points = comptime verdict.window_points(portable.window_open_lead_us, portable.window_close_latency_us);
    var trials: [points.len]u8 = @splat(0);
    var heard: [points.len]u8 = @splat(0);
    var attempts: u32 = 0;
    while (s.tally.lost == null and std.mem.min(u8, &trials) < repeats and attempts < repeats * 2) : (attempts += 1) {
        // Each point's frame lies between two that ordinary RX receives.
        if (!try s.start_attempt(&.{.{ .sequence = 0, .count = 2 * points.len + 1, .delay_us = first_us, .spacing_us = step_us }})) break;
        try s.radio.set_rx_on_when_idle(false);
        var anchored: [points.len + 1]bool = @splat(false);
        var expected = s.epoch + first_us;
        for (&anchored, 0..) |*valid, i| {
            try s.listen();
            const anchor = try s.anchor(@intCast(2 * i), expected);
            try s.radio.sleep();
            const sfd = middle_us(anchor orelse {
                expected += 2 * step_us;
                continue;
            });
            valid.* = true;
            expected = sfd + 2 * step_us;
            if (i == points.len) break;
            const trial = sfd + step_us;
            try s.radio.receive_at(channel, trial -% @as(u64, @bitCast(@as(i64, points[i].x))), verdict.window_us);
            try s.wait_until(trial + 4_000);
        }
        try s.fetch_attempt();
        for (points, &trials, &heard, 0..) |point, *count, *hits, i| {
            const sequence: u8 = @intCast(2 * i + 1);
            const first = s.find(.sent, sequence - 1);
            const second = s.find(.sent, sequence);
            const hit = point.trial(.{
                .before = anchored[i],
                .after = anchored[i + 1],
                .sent = first != null and second != null and @abs(@as(i64, second.?.at_us) - first.?.at_us - step_us) <= 2,
                .heard = s.reference(sequence) != null,
            }) orelse continue;
            // A frame outside the window counts in every attempt.
            if (count.* >= repeats and (point.name == null or point.heard or !hit)) continue;
            count.* += 1;
            hits.* += @intFromBool(hit);
        }
    }
    for (points, trials, heard) |point, count, hits| {
        const name = point.name orelse {
            print("RESULT {s} ramp_sweep sfd_after_start_us={d} heard={d}/{d}", .{ suite, point.x, hits, count });
            continue;
        };
        s.judge(name, point.judge(count, hits, repeats), "sfd_after_start_us={d} window_us={d} heard={d}/{d} expected={s}", .{
            point.x, verdict.window_us, hits, count, if (point.heard) "heard" else "silent",
        });
    }
    try s.tally.end_case();
}

noinline fn missed_counter(s: *Session) !void {
    var ok = true;
    var statuses: [3]Radio.TxStatus = undefined;
    const first = try counted_tx(s, null);
    // All are under the launch stage's lead: the frame is refused before a
    // counter is spent.
    for ([_]i64{ -100, 50, 100 }, &statuses) |ahead_us, *status| {
        const tx = try counted_tx(s, ahead_us);
        status.* = tx.status;
        ok = ok and tx.status == .missed and tx.counter == null;
    }
    const last = try counted_tx(s, null);
    const consecutive = first.counter != null and last.counter == first.counter.? +% 1;
    s.check("missed_counter", ok and consecutive, "past={s} plus_50us={s} plus_100us={s} counter_before={?d} counter_after={?d}", .{
        @tagName(statuses[0]), @tagName(statuses[1]), @tagName(statuses[2]), first.counter, last.counter,
    });
}

fn counted_tx(s: *Session, ahead_us: ?i64) !Session.Tx {
    s.sequence +%= 1;
    const bytes = secured_frame(s.sequence);
    try s.submit(&.{
        .bytes = &bytes,
        .channel = channel,
        .csma_ca = false,
        .max_frame_retries = 0,
        .security = .assign_counter,
        .tx_at_us = if (ahead_us) |ahead| s.now() +% @as(u64, @bitCast(ahead)) else null,
    });
    return s.await_tx(s.now() + 10_000);
}

fn tx_result(status: Radio.TxStatus) verdict.TxResult {
    return switch (status) {
        .sent => .sent,
        .missed => .missed,
        else => .other,
    };
}

const case_attempts: verdict.Attempts = .{ .wanted = repeats, .limit = 2 * repeats };

/// The driver keeps receiving while a timed TX is queued.
pub noinline fn queue_receiving(s: *Session) !void {
    var attempts = case_attempts;
    var last: ?verdict.QueuedReceive = null;
    while (s.tally.lost == null and attempts.more()) {
        if (!try s.start_attempt(&.{.{ .sequence = 1, .delay_us = 50_000 }})) break;
        const bytes = protocol.encode_launch(launch_base);
        const tx_at = s.epoch + 70_000;
        try s.wait_until(tx_at - 40_000);
        try s.submit(&.{ .bytes = &bytes, .channel = channel, .csma_ca = false, .max_frame_retries = 0, .tx_at_us = tx_at });
        try s.wait_until(tx_at - 5_000);
        var seen: verdict.QueuedReceive = .{ .ended_early = s.tx != null, .deliveries = s.deliveries(1), .status = undefined, .peer_heard_tx = undefined };
        seen.status = tx_result((try s.await_tx(tx_at + 4_000)).status);
        try s.wait_until(tx_at + 4_000);
        try s.fetch_attempt();
        seen.peer_heard_tx = s.find(.heard, launch_base) != null;
        last = seen;
        attempts.add(verdict.queue_trial(seen));
    }
    const seen = last orelse return s.tally.end_case();
    s.judge("queue_receiving", attempts.verdict(), "good={d}/{d} attempts={d} last_status={s} last_ended_early={} last_deliveries={d} last_peer_heard_tx={}", .{
        attempts.good, attempts.wanted, attempts.made, @tagName(seen.status), seen.ended_early, seen.deliveries, seen.peer_heard_tx,
    });
    try s.tally.end_case();
}

/// A 15-byte frame that asks for an ACK arrives with a timed TX queued, and
/// the launch stage falls where `case` says.
pub noinline fn ack_case(s: *Session, case: verdict.AckCase) !void {
    const tx_after_sfd_us = case.stage_us() + portable.timed_stage_lead_us + portable.timed_launch_offset_us(false);
    var attempts = case_attempts;
    var last: ?verdict.AckExchange = null;
    while (s.tally.lost == null and attempts.more()) {
        if (!try s.start_attempt(&.{
            .{ .sequence = 1, .delay_us = first_us },
            .{ .sequence = 2, .delay_us = first_us + step_us, .ack = true },
        })) break;
        const anchor = try s.anchor(1, s.epoch + first_us) orelse {
            attempts.add(.lost);
            continue;
        };
        const tx_at = middle_us(anchor) + step_us + tx_after_sfd_us;
        const bytes = protocol.encode_launch(launch_base);
        try s.submit(&.{ .bytes = &bytes, .channel = channel, .csma_ca = false, .max_frame_retries = 0, .tx_at_us = tx_at });
        s.aborted = 0;
        const status = (try s.await_tx(tx_at + 4_000)).status;
        try s.wait_until(tx_at + 4_000);
        const aborted = s.aborted != 0;
        try s.fetch_attempt();
        const frame = s.reference(2);
        const seen: verdict.AckExchange = .{
            .status = tx_result(status),
            .deliveries = s.deliveries(2),
            .ack_sent = frame != null and frame.?.ack_sent,
            .peer_acked = if (s.find(.acked, 2) != null) true else if (s.find(.no_ack, 2) != null) false else null,
            .peer_heard_tx = s.find(.heard, launch_base) != null,
            .aborted = aborted,
        };
        last = seen;
        attempts.add(verdict.ack_trial(case, seen));
    }
    const seen = last orelse {
        s.judge(@tagName(case), .no_verdict, "good=0/{d} attempts={d} no_anchor", .{ attempts.wanted, attempts.made });
        return s.tally.end_case();
    };
    s.judge(@tagName(case), attempts.verdict(), "good={d}/{d} attempts={d} tx_at_after_sfd_us={d} last_status={s} last_deliveries={d} last_ack_sent={} last_peer_acked={?} last_aborted={} last_peer_heard_tx={}", .{
        attempts.good,   attempts.wanted, attempts.made,   tx_after_sfd_us, @tagName(seen.status),
        seen.deliveries, seen.ack_sent,   seen.peer_acked, seen.aborted,    seen.peer_heard_tx,
    });
    try s.tally.end_case();
}

const Role = @FieldType(verdict.Frame, "role");

/// The first frame of a case is its anchor, a step before `origin`. `roles`
/// has one entry for each frame, by sequence number.
const WindowCase = struct {
    name: []const u8,
    steps: []const protocol.Step,
    roles: []const Role,
    run: *const fn (s: *Session, origin: u64) anyerror!void,
};

noinline fn window_case(s: *Session, case: WindowCase) !void {
    var attempts = case_attempts;
    var deliveries: [8]usize = @splat(0);
    while (s.tally.lost == null and attempts.more()) {
        if (!try s.start_attempt(case.steps)) break;
        try s.radio.set_rx_on_when_idle(false);
        try s.listen();
        const anchor = try s.anchor(0, s.epoch + first_us);
        try s.radio.sleep();
        const origin = middle_us(anchor orelse {
            attempts.add(.lost);
            continue;
        }) + step_us;
        try case.run(s, origin);
        try s.fetch_attempt();
        var frames: [deliveries.len]verdict.Frame = undefined;
        for (case.roles, frames[0..case.roles.len], deliveries[0..case.roles.len], 0..) |role, *frame, *count, i| {
            count.* = s.deliveries(@intCast(i));
            frame.* = .{ .role = role, .sent = s.find(.sent, @intCast(i)) != null, .deliveries = count.* };
        }
        attempts.add(verdict.window_trial(frames[0..case.roles.len]));
    }
    var wanted: [deliveries.len]u8 = @splat(0);
    for (case.roles, wanted[0..case.roles.len]) |role, *count| count.* = @intFromBool(role != .silent);
    s.judge(case.name, attempts.verdict(), "good={d}/{d} attempts={d} last_deliveries={any} expected={any}", .{
        attempts.good, attempts.wanted, attempts.made, deliveries[0..case.roles.len], wanted[0..case.roles.len],
    });
    try s.tally.end_case();
}

fn at_step(sequence: u8, count: u8, after_origin_us: i32, on: u8) protocol.Step {
    return .{ .sequence = sequence, .count = count, .delay_us = @intCast(first_us + step_us + after_origin_us), .spacing_us = step_us, .channel = on };
}

const anchor_step: protocol.Step = .{ .sequence = 0, .delay_us = first_us };
const second_channel = protocol.second_channel;

const window_cases = [_]WindowCase{
    // A window on another channel opens at its start and ends the open one.
    .{
        .name = "window_handover",
        .steps = &.{
            anchor_step,
            at_step(1, 1, 5_000, channel),
            at_step(2, 4, 15_000, second_channel),
            at_step(6, 1, 18_500, channel),
            at_step(7, 1, 55_000, channel),
        },
        .roles = &.{ .proof, .heard, .heard, .heard, .silent, .proof, .silent, .proof },
        .run = window_handover,
    },
    // Sleep keeps a window that has not started and ends an open one.
    .{
        .name = "sleep_window",
        .steps = &.{ anchor_step, at_step(1, 1, 5_000, channel), at_step(2, 1, 12_000, channel), at_step(3, 1, 26_000, channel) },
        .roles = &.{ .proof, .heard, .silent, .proof },
        .run = sleep_window,
    },
    // Disable ends the open window and the next one.
    .{
        .name = "disable_windows",
        .steps = &.{
            anchor_step,
            at_step(1, 1, -5_000, second_channel),
            at_step(2, 1, 2_000, channel),
            at_step(3, 1, 8_000, channel),
            at_step(4, 3, 15_000, second_channel),
            at_step(7, 1, 45_000, channel),
        },
        .roles = &.{ .proof, .proof, .heard, .silent, .silent, .silent, .proof, .proof },
        .run = disable_windows,
    },
};

/// A window ends while a frame for another address is on air. The MAC rejects
/// the frame after that, and the receiver goes off.
noinline fn window_end_rejected(s: *Session) !void {
    var attempts = case_attempts;
    var held_us: ?u64 = null;
    var seen: verdict.WindowEnd = .{ .held = false, .closed = true };
    var later: usize = 0;
    while (s.tally.lost == null and attempts.more()) {
        if (!try s.start_attempt(&.{
            anchor_step,
            // Addressed to the DUT's usual address, the others to every receiver.
            .{ .sequence = 1, .delay_us = first_us + step_us, .ack = true },
            at_step(2, 1, 5_000, channel),
            at_step(3, 1, 15_000, channel),
        })) break;
        try s.radio.set_rx_on_when_idle(false);
        try s.listen();
        const anchor = try s.anchor(0, s.epoch + first_us);
        try s.radio.sleep();
        const sfd = middle_us(anchor orelse {
            attempts.add(.lost);
            continue;
        }) + step_us;
        held_us, const closed = try end_window_in_frame(s, sfd);
        seen = .{ .held = if (held_us) |held| held >= portable.window_close_latency_us else false, .closed = closed };
        try s.wait_until(sfd + 10_000);
        try s.listen();
        try s.wait_until(sfd + 17_000);
        try s.fetch_attempt();
        later = s.deliveries(2);
        attempts.add(verdict.window_end_trial(seen, &.{
            .{ .role = .proof, .sent = s.find(.sent, 0) != null, .deliveries = s.deliveries(0) },
            .{ .role = .silent, .sent = s.find(.no_ack, 1) != null, .deliveries = s.deliveries(1) },
            .{ .role = .silent, .sent = s.find(.sent, 2) != null, .deliveries = later },
            .{ .role = .proof, .sent = s.find(.sent, 3) != null, .deliveries = s.deliveries(3) },
        }));
    }
    s.judge("window_end_rejected", attempts.verdict(), "good={d}/{d} attempts={d} last_held_us={?d} last_closed={} last_later_deliveries={d}", .{
        attempts.good, attempts.wanted, attempts.made, held_us, seen.closed, later,
    });
    try s.tally.end_case();
}

/// How long after the window's end the frame with its SFD at `sfd` still held
/// the receiver, and whether the receiver is off at last.
fn end_window_in_frame(s: *Session, sfd: u64) !struct { ?u64, bool } {
    // The MAC reads the short address 256 us after the SFD: time enough to
    // service the end before that.
    const end = sfd + 60;
    s.radio.set_short_address(protocol.dut + 1);
    defer s.radio.set_short_address(protocol.dut);
    try s.radio.receive_at(channel, end - verdict.window_us, verdict.window_us);
    try s.wait_until(end);
    var held_us: ?u64 = null;
    // To past the longest frame and its ACK, if another sender's holds it.
    while (true) {
        const now = s.now();
        if (now >= sfd + 4_850) break;
        if (device.bench_occupancy().owned) held_us = now - end;
    }
    return .{ held_us, device.bench_occupancy().phase == .I };
}

/// Sleep turns idle RX off, with the policy still on. A timed TX leaves it off
/// while it is queued and brings it back when it ends.
noinline fn tx_after_sleep(s: *Session) !void {
    var attempts = case_attempts;
    var last: ?verdict.TxAfterSleep = null;
    var deliveries: [3]usize = @splat(0);
    while (s.tally.lost == null and attempts.more()) {
        if (!try s.start_attempt(&.{ anchor_step, at_step(1, 1, 1_000, channel), at_step(2, 1, 12_000, channel) })) break;
        const anchor = try s.anchor(0, s.epoch + first_us);
        try s.radio.sleep();
        const origin = middle_us(anchor orelse {
            attempts.add(.lost);
            continue;
        }) + step_us;
        const bytes = protocol.encode_launch(launch_base);
        const tx_at = origin + 6_000;
        try s.submit(&.{ .bytes = &bytes, .channel = channel, .csma_ca = false, .max_frame_retries = 0, .tx_at_us = tx_at });
        try s.wait_until(origin + 3_000);
        const off_before = device.bench_occupancy().phase == .I;
        const status = tx_result((try s.await_tx(tx_at + 4_000)).status);
        const seen: verdict.TxAfterSleep = .{
            .status = status,
            .off_before = off_before,
            .on_after = device.bench_occupancy().phase != .I,
        };
        last = seen;
        try s.wait_until(origin + 14_000);
        try s.fetch_attempt();
        var frames: [deliveries.len]verdict.Frame = undefined;
        for ([_]Role{ .proof, .silent, .heard }, &frames, &deliveries, 0..) |role, *frame, *count, i| {
            count.* = s.deliveries(@intCast(i));
            frame.* = .{ .role = role, .sent = s.find(.sent, @intCast(i)) != null, .deliveries = count.* };
        }
        attempts.add(verdict.tx_after_sleep_trial(seen, &frames));
    }
    const seen = last orelse {
        s.judge("tx_after_sleep", .no_verdict, "good=0/{d} attempts={d} no_anchor", .{ attempts.wanted, attempts.made });
        return s.tally.end_case();
    };
    s.judge("tx_after_sleep", attempts.verdict(), "good={d}/{d} attempts={d} last_status={s} last_off_before={} last_on_after={} last_deliveries={any} expected={any}", .{
        attempts.good, attempts.wanted, attempts.made, @tagName(seen.status), seen.off_before, seen.on_after, deliveries, [_]u8{ 1, 0, 1 },
    });
    try s.tally.end_case();
}

fn window_handover(s: *Session, origin: u64) !void {
    try s.radio.receive_at(channel, origin, 20_000);
    // Only an open window queues a successor.
    try s.wait_until(origin + 2_000);
    try s.radio.receive_at(second_channel, origin + 10_000, 20_000);
    try s.wait_until(origin + 40_000);
    try s.listen_on(second_channel);
    try s.wait_until(origin + 50_000);
    try s.listen_on(channel);
    try s.wait_until(origin + 57_000);
}

fn sleep_window(s: *Session, origin: u64) !void {
    try s.radio.receive_at(channel, origin, 20_000);
    try s.wait_until(origin - 3_000);
    try s.radio.sleep();
    try s.wait_until(origin + 8_000);
    try s.radio.sleep();
    try s.wait_until(origin + 22_000);
    try s.listen_on(channel);
    try s.wait_until(origin + 28_000);
}

fn disable_windows(s: *Session, origin: u64) !void {
    try s.listen_on(second_channel);
    try s.wait_until(origin - 3_000);
    try s.radio.sleep();
    try s.radio.receive_at(channel, origin, 20_000);
    try s.wait_until(origin + 3_500);
    try s.radio.receive_at(second_channel, origin + 10_000, 20_000);
    try s.radio.disable();
    try s.radio.enable();
    try s.wait_until(origin + 32_000);
    try s.listen_on(second_channel);
    try s.wait_until(origin + 40_000);
    try s.listen_on(channel);
    try s.wait_until(origin + 47_000);
}
