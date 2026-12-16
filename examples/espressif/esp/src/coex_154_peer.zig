//! Free-running IEEE 802.15.4 peer for the nRF coexistence bench.
const std = @import("std");
const bench = @import("ieee802154_bench.zig");
const Radio = bench.Interface;

pub const panic = bench.panic;
pub const std_options = bench.std_options;
pub const microzig_options = bench.options();
pub const esp_ieee802154_portable = bench.portable_options;

comptime {
    bench.export_startup();
}

const period_us = 20_000;
const signature = "CXH3";
var device: bench.Driver = .{};

const Counts = struct {
    tx: u32 = 0,
    completed: u32 = 0,
    acked: u32 = 0,
    rx: u32 = 0,
    faults: u32 = 0,
    missed_ticks: u32 = 0,
    tx_deadline: ?u64 = null,
    bad_terminal: bool = false,

    fn event(self: *Counts, ev: Radio.Event) void {
        switch (ev) {
            .rx => |rx| {
                if (rx.bytes.len >= 13 and std.mem.eql(u8, rx.bytes[5..13], "\x03\x00\x01\x00CXNR"))
                    self.rx +%= 1;
            },
            .tx_done => |done| {
                if (self.tx_deadline == null) self.bad_terminal = true;
                self.tx_deadline = null;
                self.completed = self.tx;
                switch (done.status) {
                    .acked => self.acked +%= 1,
                    .no_ack => {},
                    else => self.bad_terminal = true,
                }
            },
            .fault => |fault| {
                self.faults += 1;
                bench.report_polled_fault(fault);
            },
            else => {},
        }
    }
};

pub fn main() void {
    run() catch |err| while (true) {
        std.log.err("COEX_154_PEER FAIL error={t}", .{err});
        bench.pause_ms(2000);
    };
}

fn run() !void {
    var heap = try bench.microzig.Allocator.init_with_heap(16_384);
    const radio = try bench.open(&device, heap.allocator(), 3);
    try radio.receive(bench.channel);

    var counts: Counts = .{};
    var next = radio.now_us();
    var offer = false;
    var report_at = next + 5_000_000;
    std.log.info("COEX_154_PEER ready channel={d} pan=0x{x} period_us={d}", .{ bench.channel, bench.pan, period_us });
    while (counts.faults == 0 and !counts.bad_terminal) {
        // Read the clock before the drain, so a preemption after it cannot
        // turn a terminal published before the deadline into a miss.
        const drained_at = radio.now_us();
        while (radio.poll()) |ev| counts.event(ev);
        if (counts.faults != 0 or counts.bad_terminal) break;
        if (counts.tx_deadline) |deadline| {
            if (drained_at >= deadline) return error.TxDidNotTerminate;
        }
        const now = radio.now_us();
        if (now >= next) {
            // Retry a refused offer within its tick and keep the clock
            // anchored to the schedule. Missed offers never enter TX totals.
            if (offer) counts.missed_ticks +%= 1;
            const ticks = (now - next) / period_us + 1;
            counts.missed_ticks +%= @truncate(ticks - 1);
            next += ticks * period_us;
            offer = true;
        }
        if (offer and counts.tx_deadline == null) {
            var bytes: [Radio.max_frame_len]u8 = @splat(0);
            const seq = counts.tx +% 1;
            bytes[0..11].* = bench.frame(3, 1, @truncate(seq), true, signature[0..2].*);
            bytes[11..13].* = signature[2..4].*;
            // Each payload carries the completed totals from the previous
            // data frame. The current ACK is known only after its TX terminal.
            std.mem.writeInt(u32, bytes[13..17], counts.completed, .little);
            std.mem.writeInt(u32, bytes[17..21], counts.acked, .little);
            std.mem.writeInt(u32, bytes[21..25], counts.rx, .little);
            // No CCA or retries. The AR bit requests a hardware ACK from the DUT.
            radio.transmit(&.{
                .bytes = &bytes,
                .channel = bench.channel,
                .csma_ca = false,
                .max_frame_retries = 0,
            }) catch |err| switch (err) {
                error.Busy => continue,
                else => return err,
            };
            offer = false;
            counts.tx = seq;
            counts.tx_deadline = now + 30_000;
        }
        if (now >= report_at) {
            report_at = now + 5_000_000;
            std.log.info("COEX_154_PEER tx={d} acked={d} rx={d} missed_ticks={d}", .{
                counts.tx, counts.acked, counts.rx, counts.missed_ticks,
            });
        }
    }
    return if (counts.bad_terminal) error.UnexpectedTxOutcome else error.RadioFault;
}
