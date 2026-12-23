//! Start the C6 or H2 first, then boot the XIAO nRF52840 IEEE 802.15.4 self-test.
//! Use channel 25, PAN 0x1234, ESP short 0x0001 and nRF short 0x0003.
//! Keep the other 0x0001 peer off. This image speaks the nRF test's H2
//! protocol (data DSNs 1–3 and payload "H2") and ACKs its "NRF" reply.
//! It sleeps before every TX: only the idle RX policy, which the TX restores,
//! lets it receive and ACK that reply.
//! The ESP continues sending broadcast probes for the nRF promiscuous phase.
const std = @import("std");
const bench = @import("ieee802154_bench.zig");
const Radio = bench.Interface;

pub const panic = bench.panic;
pub const std_options = bench.std_options;
pub const microzig_options = bench.options();
pub const esp_ieee802154_portable: bench.hal.radio.Portable802154 = .{ .wake = .cpu_interrupt_1 };
comptime {
    bench.export_startup();
}

const suite = "ieee802154_iface";
var heap: bench.microzig.Allocator = undefined;
var device: bench.Driver = .{};

pub fn main() void {
    run() catch |err| bench.check_error(suite, "execution", err);
    while (true) bench.pause_ms(1000);
}

fn run() !void {
    heap = try bench.microzig.Allocator.init_with_heap(16384);
    defer bench.retire(&device, suite, false);
    errdefer bench.report_failure(suite, &device, false);
    const radio = try bench.open(&device, heap.allocator(), 1);
    try radio.receive(bench.channel);
    bench.check(suite, "init", true, "channel={d} short={d}", .{ bench.channel, 1 });

    var observed: Observed = .{};
    var acked: u3 = 0;
    var completed: usize = 0;
    var deaf: usize = 0;
    var sequence: u8 = 1;
    var round_deadline = radio.now_us() + 75_000_000;
    while (true) {
        const bytes = bench.frame(1, 3, sequence, true, .{ 'H', '2' });
        try radio.sleep();
        if (radio.transmit_blocking(&.{ .bytes = &bytes, .channel = bench.channel, .csma_ca = false }, 30_000, .{ .context = &observed, .call = Observed.event })) |result| {
            completed += 1;
            deaf += @intFromBool(radio.state() != .receive);
            if (result.status == .acked and result.ack != null)
                acked |= @as(u3, 1) << @as(u2, @intCast(sequence - 1));
        } else |err| {
            if (err != error.Busy) return err;
        }
        sequence = if (sequence == 3) 1 else sequence + 1;
        const next = radio.now_us() + 300_000;
        while (radio.now_us() < next) {
            while (radio.poll()) |event| Observed.event(&observed, event);
            bench.pause_ms(1);
        }
        if (radio.now_us() < round_deadline and (observed.received == 0 or @popCount(acked) != 3)) continue;
        bench.check(suite, "idle_rx_after_tx", completed != 0 and deaf == 0, "tx={d} deaf={d}", .{ completed, deaf });
        bench.check(suite, "peer_ack", @popCount(acked) == 3 and !observed.fault, "acked={d}/3", .{@popCount(acked)});
        bench.check(suite, "ack_peer", observed.received != 0 and !observed.fault, "ack_sent={d}", .{observed.received});
        if (observed.received != 0 and @popCount(acked) == 3 and !observed.fault) break;
        if (observed.fault) {
            bench.check(suite, "fault", false, "reason={s} count={d}", .{ @tagName(observed.reason), observed.count });
            return error.HardwareFault;
        }
        round_deadline = radio.now_us() + 75_000_000;
    }
    // The sniffer needs only broadcasts. Relinquish RX and its auto-ACK
    // before continuing so a later interop run can use the same short address.
    try bench.silence(radio);
    var dsn: u8 = 0x80;
    while (true) {
        const probe = bench.frame(1, 0xffff, dsn, false, .{ 'H', '2' });
        _ = bench.send(radio, &probe, false) catch |err| if (err == error.Busy) continue else return err;
        if (dsn == 0x80) {
            const state = radio.state();
            bench.check(suite, "idle_off_after_tx", state == .sleep, "state={t}", .{state});
        }
        dsn +%= 1;
        bench.pause_ms(300);
    }
}

const Observed = struct {
    received: usize = 0,
    fault: bool = false,
    reason: Radio.FaultReason = .unexpected_disabled,
    count: u32 = 0,

    fn event(context: ?*anyopaque, item: Radio.Event) void {
        const self: *Observed = @ptrCast(@alignCast(context.?));
        switch (item) {
            .rx => |rx| if (rx.fcs_ok and rx.ack_sent and !rx.acked_with_frame_pending and
                std.mem.eql(u8, rx.bytes, &.{ 0x61, 0x88, 0x20, 0x34, 0x12, 1, 0, 3, 0, 'N', 'R', 'F' }))
            {
                self.received += 1;
            },
            .fault => |fault| {
                bench.report_polled_fault(fault);
                self.fault = true;
                self.reason = fault.reason;
                self.count = fault.count;
            },
            else => {},
        }
    }
};
