//! Runs an LP companion and the portable IEEE 802.15.4 driver in one C6 image.
//! The HP core listens on channel 25 and sends broadcast frames while it
//! trades inputs with the LP echo companion. No peer is needed. Radio
//! events raise the modem LP interrupt, which the companion must ignore.
//! The companion reports how often it woke without work, which bounds the
//! cost of those assertions. Before each kick the HP waits until the
//! companion idles in a wait. In the PMU variant each kick must then restart
//! it exactly once; in the interrupt-wait variant it must never restart.
const bench = @import("ieee802154_bench.zig");
const echo_status = @import("lp_echo_status.zig");
const microzig = bench.microzig;
const hal = bench.hal;
const lp = hal.lp_companion;
const Radio = bench.Interface;

pub const panic = bench.panic;
pub const std_options = bench.std_options;
pub const lp_deep_companion = true;
pub const esp_ieee802154_portable: hal.radio.Portable802154 = .{ .wake = .cpu_interrupt_1 };
pub const microzig_options: microzig.Options = .{
    .cpu = .{ .on_fatal = .halt, .interrupt_stack = .{ .enable = true, .size = @max(8192, hal.radio.ieee802154_portable.minimum_interrupt_stack) } },
    .interrupts = .{
        .interrupt28 = hal.rtos.interrupt_handler,
        .interrupt29 = hal.radio.ieee802154_portable.interrupt_handler,
        .interrupt30 = hal.radio.interrupt_handler,
        // The companion owns interrupt 31.
    },
    .hal = .{
        .usb_serial_jtag_log_hold_size = 0,
        .rtos = .{ .enable = true, .interrupt = .interrupt28 },
        .radio = .{ .radios = .{ .wifi = false, .ieee802154 = true } },
        // Must equal the descriptor of `lp_echo_companion.zig`.
        .lp_companion_descriptor = .{ .pmu_sleep = pmu_sleep },
        .lp_companion_image = @embedFile("lp_image"),
    },
};
comptime {
    bench.export_startup();
}

const pmu_sleep = @import("lp_echo_options").pmu_sleep;
const suite = if (pmu_sleep) "lp_ieee802154_pmu" else "lp_ieee802154";
const baseline_rounds = 5;
const rounds = 200;
const held_rounds = 10;
const held_ms = 20;
var heap: microzig.Allocator = undefined;
var device: bench.Driver = .{};
var radio_open = false;
/// The companion's state in LP RAM, from the status query.
var status: *const volatile echo_status.Status = undefined;

pub fn main() void {
    run() catch |err| {
        bench.check_error(suite, "execution", err);
        if (radio_open) bench.retire(&device, suite, false);
        bench.check(suite, "done", false, "", .{});
    };
    while (true) bench.pause_ms(1000);
}

fn run() !void {
    // Give the host time to open the console before the first line.
    bench.pause_ms(2000);
    const boot = lp.boot();
    if (lp.startup_result()) |_| {
        bench.check(suite, "companion_start", true, "boot={s}", .{@tagName(boot.classification)});
    } else |err| {
        bench.check(suite, "companion_start", false, "boot={s} error={s}", .{ @tagName(boot.classification), @errorName(err) });
        return err;
    }

    // After an HP-only reset the companion keeps running with its last
    // input and possibly an undrained result. Discard the result and start
    // from a random input. The companion never answers its startup input 0.
    _ = try lp.drain();
    try query_status();
    // Inputs stay below the status query.
    var input = (hal.rng.random_u32() & 0x3fff_ffff) | 1;

    // A baseline with the radio off separates companion faults from radio ones.
    var observed: Observed = .{};
    var off: Passes = .{};
    for (0..baseline_rounds) |_| {
        try echo(input, null, &observed, &off);
        input +%= 1;
    }
    bench.check(suite, "echo_radio_off", off.misses == 0, "rounds={d} idle_passes={d} max={d} starts={d} restart_misses={d}", .{ baseline_rounds, off.total, off.max, off.starts, off.misses });

    heap = try microzig.Allocator.init_with_heap(16384);
    const radio = try bench.open(&device, heap.allocator(), 1);
    radio_open = true;
    try radio.receive(bench.channel);
    bench.check(suite, "radio_open", true, "channel={d}", .{bench.channel});

    // Each round sends a broadcast frame, then trades an input with the
    // companion while the radio is back in receive.
    var sent: u32 = 0;
    var on: Passes = .{};
    for (0..rounds) |round| {
        const bytes = bench.frame(1, 0xffff, @truncate(round), false, .{ 'L', 'P' });
        const done = try bench.send(radio, &bytes, false);
        if (done.status == .sent) sent += 1;
        try echo(input, radio, &observed, &on);
        input +%= 1;
        if (observed.fault) break;
    }
    bench.check(suite, "echo_radio_on", !observed.fault and on.misses == 0, "rounds={d} idle_passes={d} max={d} starts={d} restart_misses={d}", .{ rounds, on.total, on.max, on.starts, on.misses });

    // Hold off the HP radio ISR from before a transmission starts until after
    // it completes, so its modem event stays unserviced for the whole window.
    // Kick the companion inside the window and require its answer before the
    // window ends. Count the rounds whose modem bit was asserted at the kick
    // and still at the end of the window, so the answer came while it was.
    var held: Passes = .{};
    var modem_held: u32 = 0;
    for (0..held_rounds) |round| {
        const bytes = bench.frame(1, 0xffff, @truncate(round), false, .{ 'L', 'H' });
        const idle = try await_idle();
        var still_idle = false;
        const reply = blk: {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            const start = hal.time.get_time_since_boot();
            try radio.transmit(&.{ .bytes = &bytes, .channel = bench.channel, .csma_ca = false, .max_csma_backoffs = 0, .max_frame_retries = 0 });
            spin_until(start, held_ms * 1000 / 2);
            const modem_at_kick = modem_asserted();
            // The PMU companion sleeps through the window. The interrupt-wait
            // one may take passes for the modem bit, but must not restart.
            still_idle = status.starts == idle.starts and (!pmu_sleep or status.waits == idle.waits);
            try lp.kick(input);
            var reply: ?lp.Result = null;
            while (!elapsed(start, held_ms * 1000)) {
                if (reply == null) reply = try lp.drain();
            }
            if (modem_at_kick and modem_asserted()) modem_held += 1;
            break :blk reply;
        };
        if (!still_idle) held.miss(input, "woke before the kick");
        if (try await_tx(radio, &observed) == .sent) sent += 1;
        held.add(idle, try check_answer(input, reply orelse try report_timeout(input)));
        input +%= 1;
    }
    while (bench.poll_with_fault_log(radio)) |event| observed.event(event);
    bench.check(suite, "echo_radio_held", !observed.fault and held.misses == 0 and modem_held == held_rounds, "rounds={d} hold_ms={d} modem_held={d} idle_passes={d} max={d} starts={d} restart_misses={d}", .{ held_rounds, held_ms, modem_held, held.total, held.max, held.starts, held.misses });
    const frames = rounds + held_rounds;
    bench.check(suite, "radio", sent == frames and !observed.fault, "sent={d}/{d} fault={}", .{ sent, frames, observed.fault });

    const fault = try lp.fault();
    bench.check(suite, "companion_fault", fault == .none, "fault={s}", .{@tagName(fault)});
    radio_open = false;
    bench.retire(&device, suite, false);
    const misses = off.misses + on.misses + held.misses;
    bench.check(suite, "done", sent == frames and misses == 0 and modem_held == held_rounds and !observed.fault and fault == .none, "", .{});
}

/// Companion passes that found no new input, its start count, and the
/// answers whose start count broke the per-exchange restart rule.
const Passes = struct {
    total: u32 = 0,
    max: u32 = 0,
    starts: u32 = 0,
    misses: u32 = 0,

    /// `idle` is the start count seen just before the kick.
    fn add(self: *Passes, idle: Idle, result: lp.Result) void {
        self.total +%= result.payload[2];
        self.max = @max(self.max, result.payload[2]);
        self.starts = result.payload[3];
        const expected = if (pmu_sleep) idle.starts +% 1 else idle.starts;
        if (result.payload[3] != expected) self.miss(result.payload[0], if (pmu_sleep) "kick did not restart once" else "kick restarted");
    }

    /// Reports the first miss of a phase and counts the rest.
    fn miss(self: *Passes, input: u32, why: []const u8) void {
        if (self.misses == 0)
            bench.check(suite, "restart", false, "input={d} {s} starts={d} waits={d}", .{ input, why, status.starts, status.waits });
        self.misses += 1;
    }
};

/// The companion idle in a wait, as read from its status.
const Idle = struct { starts: u32, waits: u32 };

/// How long the status must stay unchanged to count as idle. Ending a wait
/// and entering the next takes the companion one pass.
const settle_us = 1000;

/// Waits until the companion has entered a wait after the last drain and
/// stayed in it. The drain rings the companion, so it runs once more after
/// every answer; in the PMU variant that run can be a restart.
fn await_idle() !Idle {
    const start = hal.time.get_time_since_boot();
    var seen: ?Idle = null;
    var since = start;
    while (!elapsed(start, 100_000)) {
        const waits = status.waits;
        const now: Idle = .{ .starts = status.starts, .waits = waits };
        const after_drain = waits -% status.answer_waits >= 2;
        if (status.wait_start != now.starts or status.waits != waits or !after_drain) {
            seen = null;
            continue;
        }
        if (seen) |s| if (s.starts == now.starts and s.waits == now.waits) {
            if (elapsed(since, settle_us)) return now;
            continue;
        };
        seen = now;
        since = hal.time.get_time_since_boot();
    }
    bench.check(suite, "idle", false, "starts={d} waits={d} wait_start={d} answer_waits={d}", .{ status.starts, status.waits, status.wait_start, status.answer_waits });
    return error.CompanionNotIdle;
}

/// Learns where the companion keeps its status.
fn query_status() !void {
    const start = hal.time.get_time_since_boot();
    const query = echo_status.status_query | (hal.rng.random_u32() >> 1);
    try lp.kick(query);
    while (!elapsed(start, 100_000)) {
        if (try lp.drain()) |result| {
            const address = result.payload[1];
            // A companion image ends below its fault stack at 0x5000_3700
            // (ld/esp32_c6/lp_sections.ld).
            const valid = result.payload[0] == query and address % @alignOf(echo_status.Status) == 0 and
                address >= 0x5000_0000 and address <= 0x5000_3700 - @sizeOf(echo_status.Status);
            bench.check(suite, "status", valid, "address=0x{x}", .{address});
            if (!valid) return error.BadStatus;
            status = @ptrFromInt(address);
            return;
        }
        bench.pause_ms(1);
    }
    _ = try report_timeout(query);
}

fn await_tx(radio: Radio, observed: *Observed) !Radio.TxStatus {
    const start = hal.time.get_time_since_boot();
    while (hal.time.get_time_since_boot().diff(start).to_us() < 30_000) {
        while (bench.poll_with_fault_log(radio)) |event| switch (event) {
            .tx_done => |done| return done.status,
            else => observed.event(event),
        };
        bench.pause_ms(1);
    }
    return error.TxTimeout;
}

fn elapsed(start: anytype, us: u64) bool {
    return hal.time.get_time_since_boot().diff(start).to_us() >= us;
}

fn spin_until(start: anytype, us: u64) void {
    while (!elapsed(start, us)) {}
}

/// Bit 4 of `LPPERI.INTERRUPT_SOURCE`, the modem's LP interrupt.
fn modem_asserted() bool {
    return microzig.chip.peripherals.LP_PERI.INTERRUPT_SOURCE.read().LP_INTERRUPT_SOURCE & (1 << 4) != 0;
}

/// Sends `input` to the idle companion and checks its answer.
fn echo(input: u32, radio: ?Radio, observed: *Observed, passes: *Passes) !void {
    const idle = try await_idle();
    try lp.kick(input);
    passes.add(idle, try answer(input, radio, observed));
}

/// Waits for the answer to `input`. Polls the radio while waiting when one
/// is open.
fn answer(input: u32, radio: ?Radio, observed: *Observed) !lp.Result {
    const start = hal.time.get_time_since_boot();
    while (true) {
        if (try lp.drain()) |result| return check_answer(input, result);
        if (radio) |r| while (bench.poll_with_fault_log(r)) |event| observed.event(event);
        if (elapsed(start, 100_000)) break;
        bench.pause_ms(1);
    }
    return report_timeout(input);
}

fn check_answer(input: u32, result: lp.Result) !lp.Result {
    if (result.payload[0] == input and result.payload[1] == input +% 1) return result;
    bench.check(suite, "echo", false, "input={d} payload={d},{d}", .{ input, result.payload[0], result.payload[1] });
    return error.WrongEcho;
}

/// Reports the companion's state after `input` went unanswered.
fn report_timeout(input: u32) !lp.Result {
    const fault = try lp.fault();
    bench.check(suite, "echo", false, "input={d} timeout fault={s} phase={s}", .{ input, @tagName(fault), @tagName(lp.startup_phase()) });
    if (fault == .record) {
        const r = fault.record;
        bench.check(suite, "lp_fault", false, "kind={d} mepc=0x{x} mcause=0x{x} mtval=0x{x} sources=0x{x}", .{ r.kind, r.mepc, r.mcause, r.mtval, r.sources });
    }
    return error.CompanionTimeout;
}

const Observed = struct {
    fault: bool = false,

    fn event(self: *Observed, item: Radio.Event) void {
        if (item == .fault) self.fault = true;
    }
};
