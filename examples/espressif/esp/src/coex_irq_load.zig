//! `-Dcoex_irq_load`: what listening on 802.15.4 costs the CPU beside Wi-Fi.
//!
//! Each round has three Wi-Fi loads: connected and quiet, datagrams at a
//! fixed rate, and as many as an echo window allows. Under each one the
//! 802.15.4 radio sleeps for one phase and listens for the next, and the
//! order changes from round to round.
//!
//! Two measurements stand beside each other. The driver counts its interrupts
//! and their CPU cycles. A task of the lowest priority counts how often it
//! gets around its loop, which shows all the time that anything else took,
//! the trap entry and exit included.
//!
//! The Wi-Fi peer is `softap` with `-Dcoex_wifi_echo`, or any UDP echo service.
const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const rtos = hal.rtos;
const portable = hal.radio.ieee802154_portable;
const cycle_counter = @import("cycle_counter.zig");
const bench = @import("ieee802154_bench.zig");
const options = @import("pair_options");
const Wifi = @import("coex_ieee802154_wifi.zig");

const payload_len = @import("coex_qualification.zig").load_datagram_len;
const rounds = 6;
const phase_ms = 5_000;
/// Lets the last phase's datagrams come back.
const settle_ms = 300;
const paced_every_ms = 10;
const window = 6;
const calibration_turns = 50_000;

const Traffic = enum { quiet, paced, window };

var turns: u32 = 0;
var stop_worker = false;

/// The same loop for the calibration and the task.
noinline fn work(limit: u32) linksection(".ram_text") void {
    const count: *volatile u32 = &turns;
    const stop: *volatile bool = &stop_worker;
    var left = limit;
    while (left != 0 and !stop.*) : (left -= 1) count.* +%= 1;
}

fn worker() void {
    while (!@as(*volatile bool, &stop_worker).*) work(std.math.maxInt(u32));
}

fn worked() u32 {
    return @as(*volatile u32, &turns).*;
}

/// Cycles for `calibration_turns` with nothing else running.
fn calibrate() u32 {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    work(1_000);
    const start = cycle_counter.read();
    work(calibration_turns);
    return cycle_counter.read() -% start;
}

const Boundary = struct { cycles: u32, turns: u32, load: portable.IRQ_Load };

/// The counts at one moment. Takes the driver's counts.
fn boundary(device: *portable.Radio) Boundary {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    return .{ .cycles = cycle_counter.read(), .turns = worked(), .load = device.take_irq_load() };
}

fn now_us() u64 {
    return hal.time.get_time_since_boot().to_us();
}

/// Hundredths of a percent.
fn share(part: u64, whole: u64) u32 {
    return @intCast(part * 10_000 / @max(whole, 1));
}

pub fn run(device: *portable.Radio, link: bench.Interface, allocator: std.mem.Allocator) !void {
    cycle_counter.start();
    const calibration = calibrate();
    std.log.info("COEX irq_load run={d} hold_us={d} cpu_mhz=160 turns={d} cycles={d} phase_ms={d} payload={d} paced_every_ms={d} window={d}", .{
        options.run, portable.rx_hold_us, calibration_turns, calibration, phase_ms, payload_len, paced_every_ms, window,
    });
    const task = try rtos.spawn(allocator, worker, .{}, .{ .name = "irq_load", .stack_size = 2048, .priority = .lowest });
    defer {
        @as(*volatile bool, &stop_worker).* = true;
        rtos.wait_and_free(allocator, task);
    }
    var listened_breaks: u32 = 0;
    for (0..rounds) |round| {
        for ([_]Traffic{ .quiet, .paced, .window }) |traffic| {
            for ([_]bool{ round % 2 == 1, round % 2 == 0 }) |listen| {
                const breaks = try phase(device, link, round, traffic, listen, calibration);
                if (listen and traffic == .window) listened_breaks +|= breaks;
            }
        }
    }
    // Without one, nothing here was measured.
    if (listened_breaks == 0) return error.NoBreakUnderLoad;
}

fn phase(device: *portable.Radio, link: bench.Interface, round: usize, traffic: Traffic, listen: bool, calibration: u32) !u32 {
    if (listen) {
        try link.set_rx_on_when_idle(true);
        try link.receive(bench.channel);
    } else {
        try link.set_rx_on_when_idle(false);
        try link.sleep();
    }
    rtos.sleep(.from_ms(settle_ms));
    try drain(link);

    Wifi.reset_load();
    const start = boundary(device);
    const end_us = now_us() + phase_ms * 1000;
    var due = now_us();
    while (true) {
        const now = now_us();
        if (now >= end_us) break;
        switch (traffic) {
            .quiet => {},
            .paced => if (now >= due) {
                due += paced_every_ms * 1000;
                _ = Wifi.load_outstanding();
                Wifi.send_load();
            },
            .window => for (@min(Wifi.load_outstanding(), window)..window) |_| Wifi.send_load(),
        }
        try drain(link);
        rtos.sleep(.from_ms(1));
    }
    const end = boundary(device);
    const cycles = end.cycles -% start.cycles;
    const done = end.turns -% start.turns;
    const load = end.load;
    const sent = Wifi.load_counts();

    const breaks = load.span(.rx_break);
    const holds = load.span(.hold_end);
    const other = load.span(.other);
    const free_cycles = @as(u64, done) * calibration / calibration_turns;
    std.log.info("COEX irq_load run={d} round={d} wifi={t} listen={} cycles={d} irq_share={d} free_share={d}", .{
        options.run, round, traffic, listen, cycles, share(load.total_cycles(), cycles), share(free_cycles, cycles),
    });
    inline for (.{ "rx_break", "hold_end", "other" }, .{ breaks, holds, other }) |name, span|
        std.log.info("COEX irq_load run={d} round={d} class={s} count={d} mean_cycles={d} max_cycles={d}", .{
            options.run, round, name, span.count, span.total_cycles / @max(span.count, 1), span.max_cycles,
        });
    std.log.info("COEX irq_load run={d} round={d} sent={d} refused={d} replies={d}", .{
        options.run, round, sent.sent, sent.refused, sent.replies,
    });
    if (!listen and breaks.count != 0) return error.BreakWhileAsleep;
    if (traffic != .quiet and sent.replies == 0) return error.NoWifiEcho;
    return breaks.count;
}

/// Frames of other networks can arrive. Only a fault matters here.
fn drain(link: bench.Interface) !void {
    while (bench.poll_with_fault_log(link)) |event| {
        if (event == .fault) return error.RadioFault;
    }
}
