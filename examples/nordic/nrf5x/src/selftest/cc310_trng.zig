const std = @import("std");
const microzig = @import("microzig");
const harness = @import("harness.zig");
const nrf = microzig.hal;
const counter = microzig.cpu.dwt_cycle_counter;
const opts = @import("trng_bench_options");
const cc310 = nrf.cc310;
const calibrating = !opts.ble and !opts.failure and !opts.raw;
const Bench = cc310.Driver(.{ .trng_bench = calibrating, .calibrating = calibrating });
const Sweep = cc310.Driver(.{ .trng_bench = true, .trng_wait_bound = 64_000, .calibrating = calibrating });
const Failure = cc310.Driver(.{ .trng_bench = true, .trng_repetition_cutoff = 2 });
const suite = "cc310_trng";
const step_limit_us = 1000 - 32;

pub const selftest_report_bytes = 16 * 1024;
pub const panic = microzig.panic;
pub const init = harness.init;
pub const std_options = microzig.std_options(.{});
pub const microzig_options: microzig.Options = .{
    .hal = .{
        .ble = opts.ble,
        .cc310_trng = if (opts.harvest_failure or opts.raw) .harvest else .collect,
        .usb_track_dtr = true,
    },
};
comptime {
    microzig.export_startup();
}

var radio: if (opts.ble) nrf.ble.Ble else void = if (opts.ble) .{} else {};

const BleHost = microzig.drivers.ble.host.Host;
var host: if (opts.ble) BleHost else void = undefined;
var active_epoch: if (opts.ble) @FieldType(BleHost, "connection_epoch") else void = undefined;

const max_traffic_gap_us = 1_000_000;
const Traffic = struct {
    received: u32 = 0,
    last_us: u64,
    worst_gap_us: u64 = 0,

    fn observe(self: *Traffic, now_us: u64) void {
        self.worst_gap_us = @max(self.worst_gap_us, now_us - self.last_us);
        self.last_us = now_us;
    }
};
var traffic: ?Traffic = null;

fn att_packet(peer: *const BleHost, tx: bool, pdu: []const u8) void {
    if (tx or peer.connection == null or peer.connection_epoch != active_epoch or pdu.len < 4) return;
    if (pdu[0] != 0x12 and pdu[0] != 0x52) return; // ATT Write Request or Command.
    if (std.mem.readInt(u16, pdu[1..3], .little) != microzig.drivers.ble.host.gatt.value_handle) return;
    if (traffic) |*interval| {
        interval.received +|= 1;
        interval.observe(nrf.time.get_time_since_boot().to_us());
    }
}

fn check_link() !void {
    if (host.connection == null or host.connection_epoch != active_epoch) return error.BleLinkLost;
}

fn drain_link() !void {
    for (0..256) |_| {
        radio.service();
        host.poll(0) catch |err| {
            if (err != error.Timeout) return err;
            return check_link();
        };
        try check_link();
    }
    return error.BleEventQueueDidNotDrain;
}

fn service() !void {
    if (opts.ble) {
        radio.service();
        host.poll(0) catch |err| switch (err) {
            error.Timeout => {},
            else => return err,
        };
        try check_link();
    }
    microzig.board.feed_bootloader_fallback();
}

fn connect_ble() !void {
    host = BleHost.init(radio.transport());
    host.identity = .{ .random_static = try nrf.ble.static_address() };
    try host.initialize();
    try host.advertise("CC310 TRNG");
    const deadline = nrf.time.get_time_since_boot().add_duration(.from_us(30_000_000));
    while (host.connection == null) {
        radio.service();
        host.poll(0) catch |err| switch (err) {
            error.Timeout => {},
            else => return err,
        };
        if (deadline.is_reached_by(nrf.time.get_time_since_boot())) return error.BleConnectTimeout;
        microzig.board.feed_bootloader_fallback();
    }
    active_epoch = host.connection_epoch;
    host.on_att_packet = att_packet;
}

fn off() bool {
    return microzig.chip.peripherals.CRYPTOCELL.ENABLE.raw == 0;
}

fn rng_fill(bytes: []u8) !void {
    const deadline = nrf.time.get_time_since_boot().add_duration(.from_us(1_000_000));
    if (opts.ble) {
        try nrf.ble.random_bytes(bytes);
    } else {
        try nrf.rng.fill(bytes, .enabled, deadline);
    }
}

fn sweep() !void {
    const rounds = 64;
    inline for (0..4) |rosc| {
        inline for ([_]u32{ 16, 32, 64, 128, 256, 512 }) |sample_cnt| {
            var worst_cycles: u32 = 0;
            var worst_turns: u32 = 0;
            var worst_valid_wait_turns: u32 = 0;
            var ready: u32 = 0;
            var missed: u32 = 0;
            var discards: u32 = 0;
            var by_bit: [4]u32 = @splat(0);
            var timeouts: u32 = 0;
            var watchdog: u32 = 0;
            var health_failures: u32 = 0;
            var health: Sweep.trng.BenchHealth = .{};
            for (0..rounds) |_| {
                const raw = try Sweep.trng.measure(rosc, sample_cnt);
                if (!off()) return error.StillPowered;
                worst_turns = @max(worst_turns, raw.start_turns);
                missed += @intFromBool(raw.start_missed);
                discards += @intFromBool(raw.status & 0x1e != 0);
                for (&by_bit, 1..) |*count, bit| count.* += @intFromBool(raw.status & (@as(u32, 1) << @intCast(bit)) != 0);
                watchdog += @intFromBool(raw.status & 0x10 != 0);
                timeouts += @intFromBool(!raw.start_missed and raw.status & 0x1f == 0);
                if (raw.status & 0x1f == 1) {
                    worst_cycles = @max(worst_cycles, raw.collection_cycles);
                    ready += 1;
                    worst_valid_wait_turns = @max(worst_valid_wait_turns, raw.wait_turns);
                    if (health.test_sample(&raw.raw, Sweep.trng.bench_repetition_cutoff) != null)
                        health_failures += 1;
                }
                try service();
            }
            harness.check(suite, "sweep", ready != 0 and health_failures == 0, "rosc={d} sample_cnt={d} n={d} ready={d} misses={d} discarded={d} timeouts={d} watchdog={d} health_failures={d} noise_enable_to_ready_cycles={d} max_start_turns={d} max_valid_wait_turns={d} error_bits={any}", .{
                rosc, sample_cnt, rounds, ready, missed, discards, timeouts, watchdog, health_failures, worst_cycles, worst_turns, worst_valid_wait_turns, by_bit,
            });
        }
    }
}

fn throughput(name: []const u8) !void {
    var bytes: [256]u8 = undefined;
    try rng_fill(&bytes);
    defer std.crypto.secureZero(u8, &bytes);
    const now = nrf.time.get_time_since_boot();
    const before = Bench.trng.health();
    const start = counter.read();
    const result = Bench.trng.xor_fill(&bytes, now.add_duration(.from_us(2_000_000)));
    const returned_at = counter.read();
    Bench.trng.bench_finish_steps(returned_at);
    try result;
    const cycles = returned_at -% start;
    const after = Bench.trng.health();
    if (after.startup_remaining != 0) return error.StartupIncomplete;
    harness.check(suite, name, off() and after.failure == null and cycles != 0 and after.harvested > before.harvested, "n=1 xor_fill_entry_to_return bytes_per_sec={d} cycles={d} startup_collections={d} startup_cycles={d} started={d} harvested={d} discarded={d}", .{
        @as(u64, bytes.len) * 64_000_000 / @max(cycles, 1),
        cycles,
        before.startup_remaining - after.startup_remaining,
        if (before.startup_remaining != 0) Bench.trng.startup_cycles else 0,
        after.started - before.started,
        after.harvested - before.harvested,
        after.discarded - before.discarded,
    });
}

fn cycles_to_us(cycles: u32) u32 {
    return (cycles + 63) / 64;
}

fn calibration() void {
    const timings = Bench.trng.spans;
    const costs = Bench.trng.step_costs;
    const full_start = timings.start.max;
    const miss = timings.full_readback_miss;
    const latch = timings.full_readback_latch;
    harness.check(suite, "calibration_samples", timings.full_readback_starts != 0 and
        timings.power_poll.n != 0 and miss.n != 0 and latch.n != 0, "full read-back starts={d} sign-on polls={d} miss_samples={d} latch_samples={d}", .{
        timings.full_readback_starts, timings.power_poll.n, miss.n, latch.n,
    });
    const shutdown_limit = costs.start + costs.shutdown();
    inline for (.{ .{ "readback_miss_exit", miss }, .{ "readback_latch_exit", latch } }) |path| {
        harness.check(suite, path[0], path[1].n != 0 and cycles_to_us(path[1].max) <= shutdown_limit, "RNG start handoff through shutdown and return n={d} cycles={d} limit_us={d}", .{
            path[1].n, path[1].max, shutdown_limit,
        });
    }
    inline for (.{
        .{ "C_up_opening", "before opening check to ENABLE", timings.opening, costs.opening, timings.opening.max },
        .{ "C_up_span", "ENABLE to signed HOST_SIGNATURE, double for wait bound", timings.power_span, costs.power_span, timings.power_span.max },
        .{ "C_up_tail", "matching HOST_SIGNATURE to RNG start handoff, plus re-read allowance", timings.power_tail, costs.power_tail, timings.power_tail.max + timings.power_poll.max },
        .{ "C_start", "RNG start handoff to first sample admission, with every read-back turn exercised", timings.start, costs.start, full_start },
        .{ "C_turn", "before sample admission through poll and classification to next turn or read-out", timings.turn, costs.turn, timings.turn.max },
        .{ "C_harvest", "terminal sample classification, EHR read-out, health tests and XOR/append to shutdown", timings.harvest, costs.harvest, timings.harvest.max },
        .{ "C_off", "shutdown handoff or failed sample admission through RNG clock-off to host interrupt clear", timings.off, costs.off, timings.off.max },
        .{ "C_exit", "host interrupt clear through power-off to next bracket admission or API return", timings.exit, costs.exit, timings.exit.max },
        .{ "C_mix", "before initial admission through XOR and retry setup to first bracket admission or API return", timings.mix, costs.mix, timings.mix.max },
    }) |item| {
        const measured = cycles_to_us(item[4]);
        harness.check(suite, item[0], item[2].n != 0 and item[4] != 0 and measured <= item[3], "{s}; xor_fill without radio n={d} cycles={d} proposed_us={d} held_us={d}", .{
            item[1], item[2].n, item[4], measured, item[3],
        });
    }
    const window = costs.sample_window(Bench.trng.top_up_budget);
    const collection_us = cycles_to_us(timings.collection.max);
    harness.check(suite, "sample_window", timings.collection.n != 0, "NOISE_SOURCE to valid RNG_ISR n={d} slowest_us={d} W_top_us={d} guaranteed_yield={}", .{
        timings.collection.n, collection_us, window, collection_us <= window -| costs.turn,
    });
}

fn top_up_beside_ble() !void {
    const activity_us = 5_000_000;
    const attempt_cap = activity_us / Bench.trng.step_costs.opening_cost();
    try drain_link();
    _ = radio.low_priority_stats();
    const opened = nrf.time.get_time_since_boot();
    const activity_deadline = opened.add_duration(.from_us(activity_us));
    traffic = .{ .last_us = opened.to_us() };
    defer traffic = null;
    var attempts: u32 = 0;
    var ready_count: u32 = 0;
    var worst: u64 = 0;
    var within_limit = true;
    var sink: [32]u8 = @splat(0);
    defer std.crypto.secureZero(u8, &sink);
    while (attempts < 128 or !activity_deadline.is_reached_by(nrf.time.get_time_since_boot())) : (attempts += 1) {
        if (attempts == attempt_cap) return error.Timeout;
        try service();
        const before = Bench.trng.health();
        const start = nrf.time.get_time_since_boot();
        const result = Bench.trng.top_up();
        const elapsed = nrf.time.get_time_since_boot().to_us() - start.to_us();
        const after = Bench.trng.health();
        const outcome = if (result) |_| "success" else |err| @errorName(err);
        const path = if (after.discarded > before.discarded) "discard" else if (after.harvested > before.harvested) "harvest" else if (after.startup_remaining < before.startup_remaining) "startup" else "not_ready";
        if (elapsed > step_limit_us and within_limit) {
            within_limit = false;
            harness.append("CC310 top_up exceeded {d} us: measured {d} us path={s} result={s}\r\n", .{ step_limit_us, elapsed, path, outcome });
        }
        if (!off()) return error.StillPowered;
        if (result) |_| {
            ready_count += @intFromBool(after.harvested > before.harvested);
        } else |err| {
            if (err != error.NotReady) return err;
        }
        worst = @max(worst, elapsed);
        _ = Bench.trng.mix(&sink);
    }
    var observed = traffic.?;
    observed.observe(nrf.time.get_time_since_boot().to_us());
    traffic = null;
    const events = radio.low_priority_stats().handled;
    // Process queued events from the final timed call before declaring that
    // the same link stayed up. The drain does not add traffic to the window.
    try drain_link();
    const after = Bench.trng.health();
    const costs = Bench.trng.step_costs;
    const collection = Bench.trng.collection_us orelse return error.MissingCollectionCalibration;
    const required = collection <= costs.sample_window(Bench.trng.top_up_budget) -| costs.turn;
    harness.check(suite, "top_up", events != 0 and observed.received != 0 and observed.worst_gap_us <= max_traffic_gap_us and attempts != 0 and (!required or ready_count != 0) and within_limit and after.failure == null, "connected top_up entry-return RTC n={d} harvested={d} harvest_required={} mpsl_events={d} writes={d} write_gap_us={d} write_gap_limit_us={d} max_us={d} limit_us={d} latch={any}", .{
        attempts, ready_count, required, events, observed.received, observed.worst_gap_us, max_traffic_gap_us, worst, step_limit_us, after.failure,
    });
}

fn failure() !void {
    const p = std.crypto.ecc.P256.basePoint.affineCoordinates();
    const one = std.crypto.ecc.P256.Fe.one.toBytes(.big);
    for (0..64) |_| {
        if (opts.harvest_failure) {
            // The fallback hook opens one bracket long enough for a collection
            // without adding a TRNG wait to the operation.
            var point: [3][32]u8 = .{ p.x.toBytes(.big), p.y.toBytes(.big), one };
            try Failure.p256.normalize_jac(&point);
        } else {
            var scratch: [24]u8 = @splat(0);
            defer std.crypto.secureZero(u8, &scratch);
            const deadline = nrf.time.get_time_since_boot().add_duration(.from_us(20_000));
            Failure.trng.xor_fill(&scratch, deadline) catch |err| switch (err) {
                error.TrngFailed => {},
                else => return err,
            };
        }
        if (!off()) return error.StillPowered;
        if (Failure.trng.health().failure != null) break;
    }
    const health = Failure.trng.health();
    harness.check(suite, "latch", health.failure == .repetition and Failure.trng.bench_buffer_is_clear(), "started={d} missed={d} discarded={d} not_ready={d}", .{ health.started, health.start_misses, health.discarded, health.not_ready });

    var bytes: [16]u8 = undefined;
    try rng_fill(&bytes);
    const original = bytes;
    if (opts.harvest_failure) {
        const mixed = cc310.trng.mix(&bytes);
        harness.check(suite, "rng_only", mixed == 0 and std.mem.eql(u8, &bytes, &original), "mixed={d}", .{mixed});
    } else {
        const deadline = nrf.time.get_time_since_boot().add_duration(.from_us(10_000));
        const fill_failed = if (cc310.trng.xor_fill(&bytes, deadline)) |_| false else |err| err == error.TrngFailed;
        const top_up_failed = if (cc310.trng.top_up()) |_| false else |err| err == error.TrngFailed;
        harness.check(suite, "collect_failed", fill_failed and top_up_failed and off() and std.mem.eql(u8, &bytes, &original), "", .{});
    }
}

const RawStream = struct {
    var line: [96]u8 = undefined;
    var start: usize = 0;
    var end: usize = 0;
    var delivery: @import("cc310_raw_delivery.zig").Delivery = .{};
    var replay_at: u64 = 0;
    var finished = false;
    var misses: u32 = 0;
    const target_count = 5209; // At least 1,000,000 binary samples for SP 800-90B.

    pub fn reopen(_: RawStream) void {
        start = 0;
        replay_at = 0;
    }

    pub fn command(_: RawStream, line_received: []const u8) void {
        if (finished or end == 0) return;
        if (delivery.ack(line_received, start == end)) {
            start = 0;
            end = 0;
        }
    }

    pub fn step(_: RawStream, serial: anytype) void {
        if (end != 0) {
            const now = nrf.time.get_time_since_boot().to_us();
            if (start == end and now >= replay_at) start = 0;
            if (start != end) {
                start += serial.write(line[start..end]);
                replay_at = now + 2_000_000;
            }
            _ = serial.flush();
            return;
        }
        if (delivery.count == target_count) {
            set_line("SELFTEST cc310_trng_raw DONE pass=1 fail=0 records={d} bits={d}\r\n", .{ target_count, target_count * 192 });
            finished = true;
            return;
        }
        const raw = Sweep.trng.measure(0, 128) catch {
            set_line("SELFTEST cc310_trng_raw DONE pass=0 fail=1\r\n", .{});
            finished = true;
            return;
        };
        if (raw.status & 0x1f != 1 or !off()) {
            misses += 1;
            if (misses >= 128 or !off()) {
                set_line("SELFTEST cc310_trng_raw DONE pass=0 fail=1\r\n", .{});
                finished = true;
            }
            return;
        }
        misses = 0;
        const bytes = std.mem.asBytes(&raw.raw);
        set_line("RAW {d} {s}\r\n", .{ delivery.count, std.fmt.bytesToHex(bytes.*, .lower) });
    }

    fn set_line(comptime format: []const u8, args: anytype) void {
        const text = std.fmt.bufPrint(&line, "\r\n" ++ format, args) catch unreachable;
        start = 0;
        end = text.len;
    }
};

fn run() !void {
    try counter.enable();
    if (opts.ble) {
        try connect_ble();
        return top_up_beside_ble();
    }
    if (opts.failure) return failure();
    try sweep();
    try throughput("with_startup");
    try service();
    const primed = Bench.trng.bench_fill_buffer(nrf.time.get_time_since_boot().add_duration(.from_us(20_000)));
    Bench.trng.bench_finish_steps(counter.read());
    try primed;
    try throughput("after_startup");
    try service();
    var sink: [32]u8 = @splat(0);
    _ = Bench.trng.mix(&sink);
    std.crypto.secureZero(u8, &sink);
    Bench.trng.bench_full_readback = true;
    const top_up_result = Bench.trng.top_up();
    Bench.trng.bench_finish_steps(counter.read());
    Bench.trng.bench_full_readback = false;
    top_up_result catch |err| if (err != error.NotReady) return err;
    Bench.trng.bench_prepare_miss(false);
    const missed = Bench.trng.top_up();
    Bench.trng.bench_finish_steps(counter.read());
    missed catch |err| if (err != error.NotReady) return err;
    if (missed != error.NotReady or !off()) return error.ExpectedStartMiss;

    Bench.trng.bench_prepare_miss(true);
    const latched = Bench.trng.top_up();
    Bench.trng.bench_finish_steps(counter.read());
    latched catch |err| if (err != error.TrngFailed) return err;
    if (latched != error.TrngFailed or !Bench.trng.bench_buffer_is_clear() or !off())
        return error.ExpectedDiscardLatch;
    calibration();
}

pub fn main() void {
    if (opts.ble) {
        radio.init(.crystal) catch @panic("CC310 bench BLE init failed");
        radio.enable() catch @panic("CC310 bench BLE enable failed");
    }
    harness.start_terminal();
    if (opts.raw) {
        counter.enable() catch {
            harness.check(suite, "cycle_counter", false, "", .{});
            harness.finish_terminal(suite);
        };
        harness.stream_terminal(RawStream{});
    }
    run() catch |err| harness.check(suite, "run", false, "error={s}", .{@errorName(err)});
    harness.finish_terminal(suite);
}
