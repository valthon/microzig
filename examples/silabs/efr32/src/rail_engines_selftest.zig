//! Whether RAIL leaves the Secure Engine mailbox and RADIOAES to their
//! drivers, on a bare XIAO MG24. See "RAIL and the engines" in
//! docs/design/efr32mg24-crypto.md.
//!
//! Each state of the radio runs three times. Twice nothing of this image uses
//! the engines, and the watchpoint comparators of the CPU record every access
//! to their registers, once in the Security alias that the drivers use and
//! once in the other one. The third time AES blocks run in the foreground and
//! in RAIL's callback, and P-256 jobs run back to back. RAIL initializes only
//! once per boot, so the image resets the chip once to watch that twice too.
//!
//! The comparators see the CPU alone. If the radio's own sequencer used an
//! engine, only wrong answers could show it.
const std = @import("std");
const mz = @import("microzig");
const rail = @import("rail");
const trial = @import("rail_trial.zig");
const plan = @import("crypto_selftest_plan.zig");
const address_watch = @import("address_watch.zig");
const frame = @import("selftest.zig");
const hal = mz.hal;
const clocks = hal.clocks;
const radioaes = hal.radioaes;
const se = hal.se;
const time = hal.time;
const watchdog = hal.watchdog;
const p = mz.chip.peripherals;

pub const panic = mz.panic;
pub const microzig_options: mz.Options = .{ .hal = .{
    .radio = .{},
    .claims = &.{ se.resources(), radioaes.resources(), watchdog.resources() },
} };

comptime {
    mz.export_startup();
}

const events = trial.base_events | rail.SL_RAIL_EVENT_RSSI_AVERAGE_DONE | rail.SL_RAIL_EVENT_RX_SYNC_0_DETECT;
const State = enum { calibration, receive, transmit, cca, energy, idle };

const dwell_us = 300_000;
/// Longer than the dwell, for a calibration that takes long.
const state_limit_us = 15_000_000;
const operation_limit_us = 100_000;
const watchdog_us = 4_000_000;
const feed_interval_us = 100_000;
/// Rounds of one state. They bound it if the time base stops.
const round_limit = 50_000_000;
const operation_minimum = 10;
const job_minimum = 10;
const block_minimum = 10;

/// Radio events since the start of the operation. The callback writes it.
var observed: rail.sl_rail_events_t = 0;
var calibration_pending = false;
var encrypt_in_callback = false;
/// The callback owns it while `encrypt_in_callback` is set.
var callback_blocks: Blocks = .{};

const Blocks = struct {
    count: u32 = 0,
    wrong: u32 = 0,
    longest_cycles: u32 = 0,

    fn run(self: *Blocks) void {
        const vector = &plan.aes_vectors[0];
        var block: [16]u8 = undefined;
        const started = clocks.cycles();
        const result = radioaes.encrypt_block(&vector.key, vector.plain[0..16], &block);
        const cycles = clocks.cycles() -% started;
        self.count += 1;
        if (result) |_| {
            if (!std.mem.eql(u8, &block, vector.cipher)) self.wrong += 1;
        } else |_| self.wrong += 1;
        self.longest_cycles = @max(self.longest_cycles, cycles);
    }
};

const Jobs = struct {
    running: bool = false,
    count: u32 = 0,
    wrong: u32 = 0,

    const vector = plan.multiplications[0];

    fn start(self: *Jobs) void {
        se.start_multiply(&vector.scalar, &.{ .x = vector.peer.x, .y = vector.peer.y }) catch {
            self.wrong += 1;
            return;
        };
        self.running = true;
    }

    fn step(self: *Jobs) void {
        if (!self.running) return self.start();
        const result = se.poll() catch {
            self.running = false;
            self.wrong += 1;
            return;
        } orelse return;
        self.running = false;
        self.count += 1;
        if (!std.mem.eql(u8, &result.point.x, &vector.shared_x)) self.wrong += 1;
    }

    fn finish(self: *Jobs) void {
        const started = time.get_time_since_boot();
        for (0..round_limit) |_| {
            if (!self.running) return;
            if (time.get_time_since_boot() - started > operation_limit_us) break;
            self.step();
        }
        self.running = false;
        self.wrong += 1;
        se.cancel();
    }
};

const Load = struct { jobs: Jobs = .{}, blocks: Blocks = .{} };

fn on_events(_: rail.sl_rail_handle_t, flags: rail.sl_rail_events_t) callconv(.c) void {
    observed |= flags;
    if (flags & rail.SL_RAIL_EVENT_CAL_NEEDED != 0) calibration_pending = true;
    if (encrypt_in_callback) callback_blocks.run();
}

fn exchange(comptime T: type, value: *T, next: T) T {
    const cs = mz.interrupt.enter_critical_section();
    defer cs.leave();
    defer value.* = next;
    return value.*;
}

fn read_observed() rail.sl_rail_events_t {
    const cs = mz.interrupt.enter_critical_section();
    defer cs.leave();
    return observed;
}

// The watch over the registers of both engines.

const Comparators = struct {
    const dwt = mz.cpu.peripherals.dwt;
    const dcb = mz.cpu.peripherals.dcb;

    pub fn count(_: Comparators) u4 {
        return dwt.CTRL.read().NUMCOMP;
    }

    pub fn read_function(_: Comparators, n: u8) u32 {
        return dwt.COMPARATORS[n].FUNCTION.raw;
    }

    pub fn write_function(_: Comparators, n: u8, word: u32) void {
        dwt.COMPARATORS[n].FUNCTION.write_raw(word);
    }

    pub fn read_address(_: Comparators, n: u8) u32 {
        return @as(*volatile u32, &dwt.COMPARATORS[n].COMP).*;
    }

    pub fn write_address(_: Comparators, n: u8, word: u32) void {
        @as(*volatile u32, &dwt.COMPARATORS[n].COMP).* = word;
    }

    pub fn enable_trace(_: Comparators) void {
        dcb.DEMCR.modify(.{ .TRCENA = 1 });
    }

    pub fn trace_enabled(_: Comparators) bool {
        return dcb.DEMCR.read().TRCENA != 0;
    }

    pub fn sync(_: Comparators) void {
        asm volatile ("dsb" ::: .{ .memory = true });
    }
};

/// Everything between the first register of an engine and the next peripheral
/// (RM 4.2.4.1).
const radioaes_range: address_watch.Range = .{ .first = 0x4400_0000, .last = 0x4400_7fff };
const mailbox_range: address_watch.Range = .{ .first = 0x4c00_0000, .last = 0x4cff_ffff };
/// Bit 28 of an address selects the Non-secure alias.
const nonsecure = 0x1000_0000;

fn in_alias(range: address_watch.Range, alias: u32) address_watch.Range {
    return .{ .first = range.first | alias, .last = range.last | alias };
}

/// The CPU may have only four comparators, so the four ranges take two
/// watches.
const Aliases = enum {
    /// Those that the drivers and `hal.security` use.
    own,
    /// The others. An access to them raises an SMU fault, and the watch sees
    /// it also if the fault is cleared before its handler runs.
    other,

    fn ranges(aliases: Aliases) [2]address_watch.Range {
        const aes_alias: u32, const mailbox_alias: u32 = switch (aliases) {
            .own => .{ nonsecure, 0 },
            .other => .{ 0, nonsecure },
        };
        return .{ in_alias(radioaes_range, aes_alias), in_alias(mailbox_range, mailbox_alias) };
    }
};

comptime {
    // The registers of the drivers lie in the ranges of `own`.
    for (Aliases.own.ranges(), .{ &p.RADIOAES.STATUS, &p.SEMAILBOX_HOST.RX_STATUS }) |range, register| {
        const address = @intFromPtr(register);
        std.debug.assert(address >= range.first and address <= range.last);
    }
}

/// What one watch found, in one word of backup RAM.
const Finding = packed struct(u32) {
    const written = 0x5a7e;

    /// Accesses by anything but the control.
    aes: bool = false,
    mailbox: bool = false,
    /// The comparators and `TRCENA` were as set, up to the end.
    intact: bool = false,
    /// An access of this image to each range was seen, in that range alone.
    controlled: bool = false,
    /// For the initialization of RAIL.
    configured: bool = false,
    right_answers: bool = false,
    _: u10 = 0,
    mark: u16 = written,

    fn unused(self: Finding) bool {
        return self.mark == written and self.intact and self.controlled and !self.aes and !self.mailbox;
    }
};

const Watch = struct {
    const Registers = address_watch.Watch(Comparators);

    aliases: Aliases,
    registers: ?Registers,

    fn start(aliases: Aliases) Watch {
        return .{ .aliases = aliases, .registers = Registers.arm(.{}, aliases.ranges()) catch null };
    }

    /// Look for accesses, then prove with one of our own to each range that
    /// the same comparators still see them.
    fn finish(self: *const Watch) Finding {
        const registers = self.registers orelse return .{};
        const seen = registers.look() catch return .{};
        var finding: Finding = .{ .aes = seen[0], .mailbox = seen[1], .controlled = true };
        for (0..2) |engine| {
            read_engine(self.aliases, engine);
            const control = registers.look() catch return finding;
            finding.controlled = finding.controlled and control[engine] and !control[1 - engine];
        }
        finding.intact = true;
        return finding;
    }

    /// Read a status register, which has no effect. In the other alias the
    /// read raises an SMU fault, which is cleared before its handler can run.
    fn read_engine(aliases: Aliases, engine: usize) void {
        clocks.enable(.radioaes);
        hal.write_alias_bits(&p.CMU.RADIOCLKCTRL, .set, &.{"EN"});
        clocks.enable(.semailbox);
        clocks.gate_barrier();
        const own: usize = if (engine == 0) @intFromPtr(&p.RADIOAES.STATUS) else @intFromPtr(&p.SEMAILBOX_HOST.RX_STATUS);
        const register: *const volatile u32 = @ptrFromInt(if (aliases == .own) own else own ^ nonsecure);
        const cs = mz.interrupt.enter_critical_section();
        defer cs.leave();
        _ = register.*;
        asm volatile ("dsb" ::: .{ .memory = true });
        if (aliases == .other) hal.security.clear_faults();
    }
};

fn response_waiting() bool {
    return p.SEMAILBOX_HOST.RX_STATUS.raw & hal.field_mask(&p.SEMAILBOX_HOST.RX_STATUS, &.{"RXINT"}) != 0;
}

const Error = error{ Radio, TxFifo, NotSent, StillActive, Timeout, Assertion, WrongState } || watchdog.Error;

fn check_code(code: rail.sl_rail_status_t) Error!void {
    if (code == rail.SL_RAIL_STATUS_NO_ERROR) return;
    frame.print("RAIL status {d}\r\n", .{code});
    return error.Radio;
}

var last_feed: u64 = 0;

fn feed() Error!void {
    const now = time.get_time_since_boot();
    if (now - last_feed < feed_interval_us) return;
    last_feed = now;
    try watchdog.feed(clocks.cpu_deadline(watchdog.sync_margin_us));
}

fn stop_radio() Error!void {
    try check_code(trial.call(rail.sl_rail_idle, .{ trial.handle, rail.SL_RAIL_IDLE_ABORT, true }));
}

/// A broadcast data frame without an ACK request.
fn write_packet(sequence: u8) Error!void {
    const mac = [_]u8{ 0x01, 0x88, sequence, 0xff, 0xff, 0xff, 0xff, 0x47, 0x4d, 0x24, 0, 'A', 'E', 'S' };
    const packet = [_]u8{mac.len + 2} ++ mac;
    const cs = hal.radio.mask_interrupts();
    defer cs.leave();
    if (rail.sl_rail_write_tx_fifo(trial.handle, &packet, packet.len, true) != packet.len) return error.TxFifo;
}

const csma: rail.sl_rail_csma_config_t = .{
    .csma_min_bo_exp = 3,
    .csma_max_bo_exp = 5,
    .csma_tries = 5,
    .cca_threshold_dbm = -75,
    .cca_backoff_us = 320,
    .cca_duration_us = 128,
    .csma_timeout_us = 0,
};

const Operations = struct {
    state: State,
    started: ?u64 = null,
    done: u32 = 0,
    busy_channel: u32 = 0,
    sequence: u8 = 0,
    /// The longest time that the radio stayed active after its completion event.
    longest_tail_us: u32 = 0,

    /// Start the state or its next operation, or look at the running one.
    fn step(self: *Operations) Error!void {
        switch (self.state) {
            .receive, .idle => return,
            .calibration => {
                var image_rejection: u32 = undefined;
                try check_code(trial.call(rail.sl_rail_ieee802154_calibrate_ir_2p4_ghz, .{ trial.handle, &image_rejection }));
                try check_code(trial.call(rail.sl_rail_calibrate, .{ trial.handle, null, rail.SL_RAIL_CAL_ALL }));
                self.done += 1;
                return;
            },
            .transmit, .cca, .energy => {},
        }
        const started = self.started orelse {
            _ = exchange(rail.sl_rail_events_t, &observed, 0);
            self.started = time.get_time_since_boot();
            switch (self.state) {
                .transmit => {
                    try write_packet(self.sequence);
                    try check_code(trial.call(rail.sl_rail_start_tx, .{ trial.handle, trial.channel, rail.SL_RAIL_TX_OPTIONS_DEFAULT, null }));
                },
                .cca => {
                    try write_packet(self.sequence);
                    try check_code(trial.call(rail.sl_rail_start_cca_csma_tx, .{ trial.handle, trial.channel, rail.SL_RAIL_TX_OPTIONS_DEFAULT, &csma, null }));
                },
                .energy => try check_code(trial.call(rail.sl_rail_start_average_rssi, .{ trial.handle, trial.channel, 128, null })),
                else => unreachable,
            }
            return;
        };
        const flags = read_observed();
        const completion = switch (self.state) {
            .energy => rail.SL_RAIL_EVENT_RSSI_AVERAGE_DONE,
            else => rail.SL_RAIL_EVENTS_TX_COMPLETION,
        };
        if (flags & completion == 0) {
            if (time.get_time_since_boot() - started > operation_limit_us) return error.Timeout;
            return;
        }
        // RAIL refuses the next operation while the last one winds down. It
        // receives after a transmission, and is idle after an energy scan.
        const ending = switch (self.state) {
            .energy => rail.SL_RAIL_RF_STATE_RX | rail.SL_RAIL_RF_STATE_TX,
            else => rail.SL_RAIL_RF_STATE_TX,
        };
        const completed = time.get_time_since_boot();
        while (radio_state() & ending != 0) {
            if (time.get_time_since_boot() - completed > operation_limit_us) return error.StillActive;
        }
        self.longest_tail_us = @max(self.longest_tail_us, @as(u32, @intCast(time.get_time_since_boot() - completed)));
        self.started = null;
        self.sequence +%= 1;
        self.done += 1;
        switch (self.state) {
            .energy => {},
            .cca => if (flags & rail.SL_RAIL_EVENT_TX_CHANNEL_BUSY != 0) {
                self.busy_channel += 1;
            } else if (flags & rail.SL_RAIL_EVENT_TX_PACKET_SENT == 0) return not_sent(flags),
            else => if (flags & rail.SL_RAIL_EVENT_TX_PACKET_SENT == 0) return not_sent(flags),
        }
    }

    fn has_operations(state: State) bool {
        return switch (state) {
            .receive, .idle => false,
            .calibration, .transmit, .cca, .energy => true,
        };
    }
};

fn not_sent(flags: rail.sl_rail_events_t) Error {
    frame.print("no frame sent, events 0x{x}\r\n", .{flags});
    return error.NotSent;
}

fn radio_state() c_int {
    const cs = hal.radio.mask_interrupts();
    defer cs.leave();
    return rail.sl_rail_get_radio_state(trial.handle);
}

/// The radio is where the state should have left it.
fn check_radio_state(state: State) Error!void {
    const active = radio_state() & (rail.SL_RAIL_RF_STATE_RX | rail.SL_RAIL_RF_STATE_TX);
    switch (state) {
        .receive => if (active & rail.SL_RAIL_RF_STATE_RX == 0) return error.WrongState,
        .idle => if (active != 0) return error.WrongState,
        else => {},
    }
}

/// What goes on beside the radio: the engines work, or are watched.
const Beside = union(enum) {
    load: *Load,
    watch: struct { aliases: Aliases, into: *?Watch },
};

/// Keep the radio in one state. A watch also sees how RAIL gets there: the stop
/// of the last state and the calibrations that wait for it.
fn stay(operations: *Operations, beside: Beside) Error!void {
    const load: ?*Load = if (beside == .load) beside.load else null;
    const state = operations.state;
    if (beside == .watch) beside.watch.into.* = .start(beside.watch.aliases);
    try stop_radio();
    if (exchange(bool, &calibration_pending, false))
        try check_code(trial.call(rail.sl_rail_calibrate, .{ trial.handle, null, rail.SL_RAIL_CAL_ALL_PENDING }));
    if (state == .receive)
        try check_code(trial.call(rail.sl_rail_start_rx, .{ trial.handle, trial.channel, null }));

    const started = time.get_time_since_boot();
    for (0..round_limit) |_| {
        try feed();
        try operations.step();
        if (load) |work| {
            work.blocks.run();
            work.jobs.step();
        }
        if (trial.has_assertion()) return error.Assertion;
        const elapsed = time.get_time_since_boot() - started;
        if (elapsed > state_limit_us) return error.Timeout;
        if (elapsed < dwell_us) continue;
        if (Operations.has_operations(state) and (operations.done < operation_minimum or operations.started != null)) continue;
        if (load) |work| if (work.jobs.count < job_minimum or work.blocks.count < block_minimum) continue;
        return check_radio_state(state);
    }
    return error.Timeout;
}

fn check_unused(results: *frame.Results, comptime name: []const u8, aliases: Aliases, finding: Finding, outcome: Error!void, done: u32, tail_us: u32) void {
    const failure = if (outcome) |_| "none" else |err| @errorName(err);
    results.check(name ++ " unused", !std.meta.isError(outcome) and finding.unused(), "{s} aliases: CPU used RADIOAES {} mailbox {}, watch intact {} proven {}; operations {d}, active for {d} us after one; error {s}", .{
        @tagName(aliases), finding.aes, finding.mailbox, finding.intact, finding.controlled, done, tail_us, failure,
    });
}

fn check_state(results: *frame.Results, comptime state: State) void {
    const name = @tagName(state);
    for (std.enums.values(Aliases)) |aliases| {
        var operations: Operations = .{ .state = state };
        var watch: ?Watch = null;
        const outcome = stay(&operations, .{ .watch = .{ .aliases = aliases, .into = &watch } });
        check_unused(results, name, aliases, if (watch) |*started| started.finish() else .{}, outcome, operations.done, operations.longest_tail_us);
    }
    var operations: Operations = .{ .state = state };
    var load: Load = .{};
    _ = exchange(Blocks, &callback_blocks, .{});
    _ = exchange(bool, &encrypt_in_callback, true);
    const outcome = stay(&operations, .{ .load = &load });
    load.jobs.finish();
    _ = exchange(bool, &encrypt_in_callback, false);
    const callback = exchange(Blocks, &callback_blocks, .{});
    const failure = if (outcome) |_| "none" else |err| @errorName(err);

    // Radio interrupts lengthen a block of the foreground, but not one of the
    // callback.
    const limit = clocks.cpu_cycle_budget(radioaes.limit_us).?;
    const calls_back = switch (state) {
        .transmit, .cca, .energy => true,
        .calibration, .receive, .idle => false,
    };
    results.check(name ++ " aes", !std.meta.isError(outcome) and load.blocks.wrong == 0 and callback.wrong == 0 and
        load.blocks.count >= block_minimum and (!calls_back or callback.count != 0) and
        callback.longest_cycles < limit / 2, "foreground {d} blocks, {d} wrong, longest {d} cycles; callback {d}, {d} wrong, longest {d}, below {d}", .{
        load.blocks.count, load.blocks.wrong, load.blocks.longest_cycles, callback.count, callback.wrong, callback.longest_cycles, limit / 2,
    });
    results.check(name ++ " p256", !std.meta.isError(outcome) and load.jobs.wrong == 0 and load.jobs.count >= job_minimum and
        se.selftest.unexpected() == 0 and !response_waiting(), "{d} jobs, {d} wrong, {d} responses without a command; operations {d}, channel busy {d}; error {s}", .{
        load.jobs.count, load.jobs.wrong, se.selftest.unexpected(), operations.done, operations.busy_channel, failure,
    });
}

/// One watch over the initialization of RAIL, while a job of the mailbox runs.
fn watch_init(aliases: Aliases) Finding {
    var jobs: Jobs = .{};
    jobs.start();
    const watch: Watch = .start(aliases);
    const configured = trial.configure(on_events, events, .idle);
    var finding = watch.finish();
    jobs.finish();
    var blocks: Blocks = .{};
    for (0..block_minimum) |_| blocks.run();
    finding.configured = configured;
    finding.right_answers = jobs.count == 1 and jobs.wrong == 0 and blocks.wrong == 0 and se.selftest.unexpected() == 0;
    return finding;
}

/// The first of two boots leaves its finding in backup RAM.
const first_finding = &p.BURAM.RET[0].REG;

/// Returns the finding of the first boot in the second one.
fn take_first_finding() ?Finding {
    clocks.enable(.buram);
    const word: Finding = @bitCast(first_finding.raw);
    first_finding.write_raw(0);
    const by_software = hal.power.reset_cause & hal.field_mask(&p.EMU.RSTCAUSE, &.{"SYSREQ"}) != 0;
    return if (by_software and word.mark == Finding.written) word else null;
}

fn reset_with(finding: Finding) noreturn {
    first_finding.write_raw(@bitCast(finding));
    frame.print("init watched once, resetting for the other aliases\r\n", .{});
    frame.flush();
    hal.power.request_reset();
}

fn check_init(results: *frame.Results, aliases: Aliases, finding: Finding) void {
    check_unused(results, "init", aliases, finding, if (finding.configured) {} else error.Radio, 1, 0);
    results.check("init crypto", finding.right_answers, "a P-256 job during it, {d} AES blocks after it", .{block_minimum});
}

fn start_engines() !void {
    try se.init();
    var seed: u32 = undefined;
    try se.random(std.mem.asBytes(&seed));
    try radioaes.init(seed);
    _ = try watchdog.start(watchdog_us, clocks.cpu_deadline(10_000));
}

fn run(results: *frame.Results) void {
    const first = take_first_finding();
    // A hang in RAIL ends here instead of running into the next one.
    if (watchdog.caused_reset())
        return results.check("watchdog", false, "the last run hung", .{});
    start_engines() catch |err|
        return results.check("engines", false, "{s}", .{@errorName(err)});
    const finding = watch_init(if (first == null) .own else .other);
    check_init(results, .own, first orelse reset_with(finding));
    check_init(results, .other, finding);
    if (finding.configured) {
        inline for (comptime std.enums.values(State)) |state| check_state(results, state);
        stop_radio() catch |err| results.check("stop", false, "{s}", .{@errorName(err)});
    }
    while (trial.take_assertion()) |entry|
        results.check("assertion", false, "{d}, line {d}", .{ entry.code, entry.line });
    watchdog.stop(clocks.cpu_deadline(watchdog.sync_margin_us)) catch |err|
        results.check("watchdog stop", false, "{s}", .{@errorName(err)});
}

pub fn main() void {
    clocks.start_cycle_counter();
    mz.board.antenna_select.output(false);
    mz.board.antenna_power.output(true);
    frame.reopen_console();

    var results: frame.Results = .{};
    run(&results);
    mz.board.user_led.output(true);
    while (true) {
        const started = time.get_time_since_boot();
        frame.print("automatic ACK: needs a peer\r\n", .{});
        frame.print("reception of a peer's frames: needs a peer\r\n", .{});
        frame.print("the radio's own sequencer: not watched, only the AES and P-256 answers cover it\r\n", .{});
        results.report("rail_engines_selftest");
        results.signal(started);
    }
}
