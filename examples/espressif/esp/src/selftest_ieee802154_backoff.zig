//! Single-board check that CSMA-CA draws its first backoff from the hardware RNG.
//! Sends broadcasts with CSMA-CA on channel 25 and bins the delay from submit to
//! end of SFD by backoff slot (IEEE 802.15.4-2020 §7.4.2: 20 symbols = 320 µs,
//! macMinBe 3 gives slots 0..7). A fixed seed puts every first backoff in the same
//! slot; an RNG seed spreads them over all eight.
const std = @import("std");
const bench = @import("ieee802154_bench.zig");

pub const panic = bench.panic;
pub const std_options = bench.std_options;
pub const microzig_options = bench.options();
pub const esp_ieee802154_portable: bench.hal.radio.Portable802154 = .{ .wake = .cpu_interrupt_1 };
comptime {
    bench.export_startup();
}

const suite = "ieee802154_backoff";
const frames = 64;
const max_attempts = 4 * frames;
const min_clean = 48;
const slot_us = 320;
// Five backoffs at BE 3, 4, 5, 5, 5 (max_csma_backoffs = 4) can wait
// (7 + 15 + 31 + 31 + 31) slots = 36.8 ms before CCA and airtime.
const tx_timeout_us = 50_000;
var heap: bench.microzig.Allocator = undefined;
var device: bench.Driver = .{};

pub fn main() void {
    run() catch |err| bench.check_error(suite, "execution", err);
    std.log.info("SELFTEST {s} DONE", .{suite});
    while (true) bench.pause_ms(1000);
}

fn run() !void {
    heap = try bench.microzig.Allocator.init_with_heap(16384);
    defer bench.retire(&device, suite, false);
    errdefer bench.report_failure(suite, &device, false);
    const radio = try bench.open(&device, heap.allocator(), 1);
    // Keep RF on between frames so each delay is backoff plus a fixed launch cost.
    try radio.receive(bench.channel);

    var delays: [frames]u64 = undefined;
    var sent: usize = 0;
    var attempts: usize = 0;
    var dsn: u8 = 0;
    while (sent < frames and attempts < max_attempts) : (attempts += 1) {
        const bytes = bench.frame(1, 0xffff, dsn, false, .{ 'B', 'O' });
        dsn +%= 1;
        const start = radio.now_us();
        const done = radio.transmit_blocking(&.{
            .bytes = &bytes,
            .channel = bench.channel,
            .csma_ca = true,
            .max_csma_backoffs = 4,
            .max_frame_retries = 0,
        }, tx_timeout_us, null) catch |err| if (err == error.Busy) continue else return err;
        switch (done.status) {
            .sent => {},
            // An occupied channel uses up this frame's backoffs; try another.
            .channel_access_failure => continue,
            else => {
                bench.check(suite, "status", false, "status={s}", .{@tagName(done.status)});
                return error.UnexpectedStatus;
            },
        }
        const sfd = done.timestamp_us orelse return error.HardwareFault;
        delays[sent] = sfd - start;
        sent += 1;
        bench.pause_ms(5);
    }
    if (sent < frames) {
        bench.check(suite, "spread", false, "inconclusive sent={d}/{d} attempts={d}", .{ sent, frames, attempts });
        return;
    }

    // Bin relative to the shortest delay, centred on slot multiples, so the
    // fixed launch cost and its jitter (well under half a slot) cancel.
    const shortest = std.mem.min(u64, &delays);
    var bins: [16]u8 = @splat(0);
    for (delays) |delay| {
        const bin = @min((delay - shortest + slot_us / 2) / slot_us, bins.len - 1);
        bins[@intCast(bin)] += 1;
    }
    bench.check(suite, "histogram", true, "shortest_us={d} bins={any}", .{ shortest, bins });

    // A busy assessment adds a second backoff at a larger exponent, so most of
    // those frames land past the first-backoff window. Judge slots 0..7 only.
    const first = bins[0..8];
    var clean: usize = 0;
    var occupied: usize = 0;
    for (first) |count| {
        clean += count;
        occupied += @intFromBool(count != 0);
    }
    if (clean < min_clean) {
        bench.check(suite, "spread", false, "inconclusive clean={d}/{d}", .{ clean, frames });
        return;
    }
    const mode = std.mem.max(u8, first);
    // Uniform over eight slots with at least 48 draws: P(any slot holds half)
    // and P(<= 5 slots occupied) are each below 1e-8. A fixed seed puts every
    // first backoff in one slot.
    bench.check(suite, "spread", occupied >= 6 and 2 * mode < clean, "occupied={d} mode={d}/{d}", .{ occupied, mode, clean });
}
