//! USB logger bench protocol driven by scripts/usj_hold.py.
const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const csr = microzig.cpu.csr;
const usj = hal.usb_serial_jtag;
const usb = microzig.chip.peripherals.USB_DEVICE;
const loss = @import("usj_hold_loss.zig");
const bench_options = @import("usj_hold_options");
const service_mode = bench_options.service_mode;
const zero_hold = bench_options.zero_hold;
const timing_only = bench_options.timing_only;
const measure_timing = service_mode or (zero_hold and !bench_options.product_zero);
const full_line_payload: [128]u8 = @splat('x');
const cpu_hz = hal.clocks.Config.default.cpu_clk_freq;
const probe_slot: microzig.cpu.Interrupt = .interrupt28;
const probe_source = hal.system.CPU_Interrupt.cpu_interrupt_2;
const first_detached = 17;
const first_reattached = 37;

pub const panic = microzig.panic;
pub const microzig_options: microzig.Options = .{
    .cpu = .{ .interrupt_stack = .{ .enable = true } },
    .interrupts = if (measure_timing) .{ .interrupt28 = .{ .c = adjacency_handler } } else .{},
    .hal = .{
        .usb_serial_jtag_log_hold_size = if (zero_hold)
            0
        else if (bench_options.overflow)
            512
        else
            (hal.HAL_Options{}).usb_serial_jtag_log_hold_size,
        .usb_serial_jtag_log_interrupt = if (service_mode) .interrupt27 else null,
        .usb_serial_jtag_bench = if (zero_hold) null else if (timing_only) struct {
            pub const Timing = ServiceTrace;
        } else struct {
            pub const Timing = ServiceTrace;
            pub const Loss = LossTrace;
        },
    },
};
pub const std_options = microzig.std_options(.{ .logFn = usj.logger.log, .log_level = .info });

comptime {
    _ = microzig.export_startup();
}

var irq_runs: usize = 0;
var handler_max_cycles: usize = 0;
const SiteStats = struct { count: u32 = 0, max_cycles: u32 = 0, nested: u32 = 0, nested_max_cycles: u32 = 0 };
var logger_sites: [std.enums.values(usj.CriticalSectionSite).len]SiteStats = @splat(.{});
var clock_sites: [std.enums.values(usj.ClockSite).len]SiteStats = @splat(.{});
pub var usj_masked_latch_stats: usj.MaskedLatchStats = .{};
var edge_cycles: u32 = 0;
var adjacency_ran: bool = false;
var adjacency_passed: bool = false;

pub const critical_section_timing = struct {
    pub inline fn cycles() u32 {
        return csr.mpccr.read_raw();
    }

    pub inline fn record_site(comptime site: anytype, elapsed: u32, restores: bool) void {
        const stats = switch (@TypeOf(site)) {
            usj.CriticalSectionSite => &logger_sites[@backingInt(site)],
            usj.ClockSite => &clock_sites[@backingInt(site)],
            else => @compileError("unknown USB hold timing site"),
        };
        if (restores) {
            stats.count +|= 1;
            stats.max_cycles = @max(stats.max_cycles, elapsed);
        } else {
            stats.nested +|= 1;
            stats.nested_max_cycles = @max(stats.nested_max_cycles, elapsed);
        }
    }
};

fn adjacency_handler(_: *microzig.cpu.TrapFrame) callconv(.c) void {
    probe_source.set_pending(false);
    @as(*volatile bool, &adjacency_ran).* = true;
}

noinline fn probe_adjacency() linksection(".ram_text") bool {
    const irq = microzig.interrupt;
    {
        const cs = @call(.always_inline, irq.enter_critical_section, .{});
        defer @call(.always_inline, @TypeOf(cs).leave, .{cs});
        probe_source.set_pending(true);
        const start = critical_section_timing.cycles();
        // Give the source more than the controller's propagation delay.
        while (critical_section_timing.cycles() -% start < 32) {}
    }
    const cs = @call(.always_inline, irq.enter_critical_section, .{});
    defer @call(.always_inline, @TypeOf(cs).leave, .{cs});
    return @as(*volatile bool, &adjacency_ran).*;
}

noinline fn measure_edge() linksection(".ram_text") u32 {
    const irq = microzig.interrupt;
    const outer_start = critical_section_timing.cycles();
    const inner = inner: {
        const cs = @call(.always_inline, irq.enter_critical_section, .{});
        defer @call(.always_inline, @TypeOf(cs).leave, .{cs});
        const start = critical_section_timing.cycles();
        break :inner critical_section_timing.cycles() -% start;
    };
    return (critical_section_timing.cycles() -% outer_start) -| inner;
}

noinline fn measure_masks() void {
    const irq = microzig.cpu.interrupt;
    if (usj.interrupt_slot) |slot| irq.disable(slot);
    defer if (usj.interrupt_slot) |slot| irq.enable(slot);
    for (0..32) |_| edge_cycles = @max(edge_cycles, measure_edge());

    irq.set_type(probe_slot, .level);
    irq.set_priority(probe_slot, .highest);
    irq.map(probe_source.source(), probe_slot);
    irq.enable(probe_slot);
    adjacency_ran = false;
    adjacency_passed = probe_adjacency();
    irq.disable(probe_slot);
    irq.map(probe_source.source(), null);

    if (service_mode) {
        // The deliberate absence of a handler drives the request-cancel path.
        if (usj.lock_tx(deadline(2))) |_| {
            usj.unlock_tx();
            @panic("logger granted with its interrupt disabled");
        } else |_| {}
    }
}

const stack_marker = 0xa7;

pub fn init() void {
    // C3 TRM v1.4 registers 1.12–1.14, C6 TRM v1.2 §3.6, and
    // H2 TRM v1.2 §1.5.2. Start MPCCR before HAL enables the USB IRQ.
    if (measure_timing) {
        csr.mpcmr.write(.{ .count_en = 0, .count_sat = 0 });
        csr.mpcer.write(.{ .cycle = 1 });
        csr.mpccr.write_raw(0);
        csr.mpcmr.write(.{ .count_en = 1, .count_sat = 0 });
    }
    hal.init();
}

const ServiceTrace = struct {
    pub fn begin_handler() usize {
        return csr.mpccr.read_raw();
    }

    pub fn end_handler(start: usize) void {
        handler_max_cycles = @max(handler_max_cycles, csr.mpccr.read_raw() -% start);
        irq_runs += 1;
    }
};

fn deadline(ms: u64) microzig.drivers.time.Deadline {
    return hal.time.deadline_from(hal.time.get_time_since_boot(), .from_ms(ms));
}

fn reply(comptime format: []const u8, args: anytype) bool {
    var storage: [320]u8 = undefined;
    const line = std.fmt.bufPrint(&storage, format ++ "\r\n", args) catch unreachable;
    _ = usj.write_blocking(line, deadline(250)) catch {
        if (zero_hold and measure_timing) {
            const stats = usj_masked_latch_stats;
            // The guarded logger can report a systematic miss even when no
            // finite-deadline raw packet, including ARMED, can be sent.
            if (stats.attempts != 0 and stats.retries == stats.attempts)
                std.log.info("LATCH FAIL attempts={d} retries={d} exhausted={d} max_valid_polls={d} limit={d}", .{
                    stats.attempts, stats.retries, stats.exhausted, stats.max_valid_polls, usj.masked_valid_limit,
                });
        }
        return false;
    };
    return true;
}

var loss_ledger: loss.Ledger = .{};

const LossTrace = struct {
    pub fn sequence(comptime scope: @EnumLiteral(), args: anytype) u8 {
        return if (scope == .usj_bench) @intCast(args[0]) else 0;
    }

    pub fn drop(seq: u8) void {
        loss_ledger.drop(seq);
    }

    pub fn begin_report() void {
        loss_ledger.begin_report();
    }

    pub fn confirm_report() void {
        loss_ledger.confirm_report();
    }
};

fn number(seq: usize) void {
    std.log.scoped(.usj_bench).info("USJ SEQ {d} END", .{seq});
}

fn late_open() void {
    // Queue three boot-like lines and a later line after the host closes.
    hal.time.sleep_ms(1000);
    const before = snapshot_runs();
    for (1..4) |seq| number(seq);
    hal.time.sleep_ms(3000);
    number(4);
    hal.time.sleep_ms(1000);
    closed_runs = snapshot_runs() - before;
}

noinline fn snapshot_runs() usize {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    return irq_runs;
}

noinline fn set_pads(value: @TypeOf(usb.CONF0.read())) void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    usb.CONF0.write(value);
}

fn reset_baseline() u32 {
    usj.fold_bus_reset();
    return usj.bus_reset.count;
}

fn reattach(value: @TypeOf(usb.CONF0.read())) u32 {
    // Exclude the detach's own reset before restoring the pads.
    const mark = reset_baseline();
    set_pads(value);
    return mark;
}

fn detach_pads(saved: @TypeOf(usb.CONF0.read())) void {
    // C3 TRM v1.4 reg 30.2, C6 TRM v1.2 reg 32.3, H2 SVD USB_DEVICE.CONF0.
    var unplugged = saved;
    unplugged.USB_PAD_ENABLE = 0;
    unplugged.PAD_PULL_OVERRIDE = 1;
    unplugged.DP_PULLUP = 0;
    unplugged.DM_PULLUP = 0;
    unplugged.DP_PULLDOWN = 1;
    set_pads(unplugged);
}

fn reset_capture(detach: bool) u32 {
    for (1..first_detached) |seq| {
        number(seq);
        hal.time.sleep_ms(50);
    }
    hal.time.sleep_ms(250);
    var action_mark: u32 = 0;
    if (!detach) {
        // The host restarts the device when it receives this message.
        action_mark = reset_baseline();
        _ = reply("RESET NOW", .{});
    }

    // Simulate a self-powered replug at the USB pads. Do not call HAL
    // Disconnect: the logger must observe the bus-reset latch on its own.
    const saved = usb.CONF0.read();
    if (detach) detach_pads(saved);
    for (first_detached..loss.sequence_count + 1) |seq| {
        if (detach and seq == first_reattached) action_mark = reattach(saved);
        number(seq);
        if (seq != loss.sequence_count) hal.time.sleep_ms(50);
    }
    return reset_delta(action_mark);
}

// Only resets the logger folded during the exercise count toward it.
noinline fn reset_delta(action_mark: u32) u32 {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    return usj.bus_reset.count -% action_mark;
}

var closed_runs: usize = 0;

fn report_site(name: []const u8, data: SiteStats) void {
    _ = reply("SITE {s} count={d} max_cycles={d} max_us={d:.3} nested={d} nested_max_cycles={d}", .{
        name, data.count, data.max_cycles, cycles_to_us(data.max_cycles), data.nested, data.nested_max_cycles,
    });
}

fn cycles_to_us(cycles: u32) f64 {
    return @as(f64, @floatFromInt(cycles)) / (cpu_hz / 1_000_000);
}

noinline fn snapshot_sites() struct {
    @TypeOf(logger_sites),
    @TypeOf(clock_sites),
    if (zero_hold) usj.MaskedLatchStats else void,
} {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    return .{ logger_sites, clock_sites, if (zero_hold) usj_masked_latch_stats else {} };
}

noinline fn snapshot_irq_stats() struct {
    struct { usize, usize, f64, usize, usize },
    @TypeOf(loss_ledger.confirmed),
} {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    const stack = &microzig.cpu.interrupt_stack;
    const unused = std.mem.indexOfNone(u8, stack, &.{stack_marker}) orelse stack.len;
    return .{
        .{ irq_runs, handler_max_cycles, cycles_to_us(handler_max_cycles), stack.len - unused, closed_runs },
        loss_ledger.confirmed,
    };
}

fn report_metrics(action_resets: u32) void {
    usj.logger.flush(deadline(1000)) catch {
        _ = reply("COMPLETE flush=timeout", .{});
        return;
    };
    if (service_mode) {
        _ = usj.wait_for_host(.from_ms(3), null);
        usj.lock_tx(deadline(250)) catch {
            _ = reply("COMPLETE flush=timeout", .{});
            return;
        };
        _ = usj.tx_fifo_full();
        usj.tx_fifo_flush();
        usj.unlock_tx();
    }
    if (zero_hold) {
        _ = usj.wait_for_host(.from_ms(3), null);
        _ = usj.tx_fifo_full();
    }
    if (measure_timing) {
        measure_masks();

        // On this single core thread reads cannot preempt the body, but an
        // IRQ could update a row mid-copy. Snapshot before printing anything.
        const logger_snapshot, const clock_snapshot, const latch_snapshot = snapshot_sites();
        for (std.enums.values(usj.CriticalSectionSite), logger_snapshot) |site, data| {
            const name = @tagName(site);
            if (std.mem.startsWith(u8, name, "zero_") != zero_hold) continue;
            if (data.count != 0 or data.nested != 0) report_site(name, data);
        }
        for (std.enums.values(usj.ClockSite), clock_snapshot) |site, data| report_site(@tagName(site), data);
        if (zero_hold) _ = reply("LATCH attempts={d} retries={d} exhausted={d} max_valid_polls={d} limit={d}", .{
            latch_snapshot.attempts, latch_snapshot.retries, latch_snapshot.exhausted, latch_snapshot.max_valid_polls, usj.masked_valid_limit,
        });
        _ = reply("EDGE cycles={d} us={d:.3} cpu_hz={d} adjacency={s}", .{
            edge_cycles, cycles_to_us(edge_cycles), cpu_hz, if (adjacency_passed) "PASS" else "FAIL",
        });
    }
    const irq_stats, const confirmed = snapshot_irq_stats();
    const stats = .{action_resets} ++ irq_stats;
    _ = reply("COMPLETE flush=ok chip={s} action_resets={d} runs={d} max_cycles={d} max_us={d:.3} irq_stack_bytes={d} closed_runs={d} confirmed_losses={s}", .{@tagName(hal.compatibility.chip)} ++ stats ++ .{std.fmt.bytesToHex(confirmed, .lower)});
}

fn exercise_detach() void {
    if (!service_mode) return;
    if (hal.compatibility.chip == .esp32_c3) {
        const detached = usj.Reenumeration.detach_and_reset();
        hal.time.sleep_ms(100);
        detached.attach();
    } else {
        _ = usj.reconnect(.{}) catch @panic("reconnect refused: a radio is live");
    }
    std.log.info("USJ REATTACHED", .{});
}

fn zero_no_reader() bool {
    // Give the runner time to close the port. Disconnect at the pads as
    // well, since the USB host can consume IN packets without a CDC reader.
    hal.time.sleep_ms(1000);
    const saved = usb.CONF0.read();
    const detached = if (hal.compatibility.chip == .esp32_c3)
        usj.Reenumeration.detach_and_reset()
    else blk: {
        detach_pads(saved);
        break :blk {};
    };
    hal.time.sleep_ms(100); // Let detach settle before the guarded reset checks.
    // The first log stalls on a guarded write. The next sees the stalled FIFO.
    for (1..3) |seq| std.log.info("USJ NO READER {d} {s}", .{ seq, &full_line_payload });
    const timed_out = if (usj.write_blocking("USJ RAW NO READER", deadline(250))) |_| false else |err| err == error.Timeout;
    if (hal.compatibility.chip == .esp32_c3) detached.attach() else _ = reattach(saved);
    // Exercise the short pad-transition sections with host waits between them.
    _ = usj.reconnect(.{ .bus_reset_timeout = .from_ms(250) }) catch @panic("reconnect refused: a radio is live");
    return timed_out;
}

noinline fn mark_interrupt_stack() void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    @memset(&microzig.cpu.interrupt_stack, stack_marker);
}

pub fn main() void {
    mark_interrupt_stack();
    var action_resets: u32 = 0;
    var ran = false;
    var late = false;
    var zero_phase: enum { initial, full, no_reader, recovered } = .initial;
    var byte: [1]u8 = undefined;
    while (true) {
        const n = usj.read_blocking(&byte, deadline(100)) catch continue;
        if (n == 0) continue;
        switch (byte[0]) {
            'F' => if (zero_hold and zero_phase == .initial and reply("ARMED F mode=zero", .{})) {
                zero_phase = .full;
                for (1..9) |seq| {
                    std.log.info("USJ FULL {d} {s} END", .{ seq, &full_line_payload });
                    if (!reply("USJ RAW {d} {s} END", .{ seq, &full_line_payload })) break;
                }
                _ = reply("FULL DONE", .{});
            },
            'N' => if (zero_hold and zero_phase == .full and reply("ARMED N mode=zero", .{})) {
                if (zero_no_reader()) zero_phase = .no_reader;
            },
            'G' => if (zero_hold and zero_phase == .no_reader and reply("ARMED G mode=zero", .{})) {
                // The successful raw reply drained the FIFO. This log
                // delivers the queued loss report and confirms its count.
                usj.tx_fifo_flush();
                std.log.info("USJ READER RETURNED", .{});
                zero_phase = .recovered;
            },
            'L', 'D', 'R', 'O' => {
                if (zero_hold) continue;
                if (bench_options.overflow != (byte[0] == 'O')) continue;
                if (ran or !reply("ARMED {c} mode={s}", .{ byte[0], if (timing_only) "timing" else if (service_mode) "service" else "call" })) continue;
                ran = true;
                late = byte[0] == 'L';
                if (late) late_open() else action_resets = reset_capture(byte[0] == 'D' or byte[0] == 'O');
            },
            'T' => if (!service_mode and late) {
                late = false;
                number(5);
            },
            'M' => if (!zero_hold or zero_phase == .recovered) report_metrics(action_resets),
            'H' => exercise_detach(),
            else => {},
        }
    }
}
