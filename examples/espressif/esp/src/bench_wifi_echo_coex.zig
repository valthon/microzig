//! `bench_wifi_echo` in an image that shares the radio with 802.15.4: rounds with that radio off,
//! asleep, waking now and then (see `State`) and receiving. After each turn of the rounds it scans
//! for access points and joins its own again a few times while the 802.15.4 radio wakes and sleeps.
//!
//! `coex_154_peer` on another board acknowledges the frames and sends its own every 20 ms.
const std = @import("std");
const microzig = @import("microzig");
const bench = @import("bench_wifi_echo.zig");

const hal = microzig.hal;
const portable = hal.radio.ieee802154_portable;

// No panic path may run from flash while the cache is off.
pub const panic = std.debug.no_panic;
pub const std_options = bench.std_options;
pub const init = bench.init;
pub const wifi_echo_coex = {};
pub const esp_ieee802154_portable: hal.radio.Portable802154 = .{ .wake = .cpu_interrupt_1, .sleep_release_us = release_us };
/// Null builds the control: the driver holds its share of the air time through Sleep.
const release_us: ?u32 = 10_000;
pub const image_name = if (release_us == null) "microzig-held" else "microzig-release";
pub const microzig_options: microzig.Options = .{
    .cpu = .{ .interrupt_stack = .{ .enable = true, .size = 8192 } },
    .interrupts = .{
        .interrupt26 = hal.radio.wifi_connect_154_interrupt_handler,
        .interrupt29 = portable.interrupt_handler,
        .interrupt30 = hal.radio.interrupt_handler,
        .interrupt31 = hal.rtos.interrupt_handler,
    },
    .hal = .{
        .usb_serial_jtag_log_hold_size = 0,
        .rtos = .{ .enable = true, .priority_bits = 5, .paint_stack_byte = stack_paint },
        .radio = .{
            .radios = .{ .wifi = true, .ieee802154 = true },
            .wifi = bench.wifi_callbacks,
        },
    },
};

comptime {
    _ = microzig.export_startup();
    _ = bench;
}

/// A `sleepy` radio wakes every 100 ms and a `sleepy_fast` one every 25 ms. It sends one frame,
/// listens for 10 ms and sleeps.
pub const State = enum {
    off,
    asleep,
    sleepy,
    sleepy_fast,
    receiving,

    fn wake_period_us(state: State) ?u32 {
        return switch (state) {
            .sleepy => 100_000,
            .sleepy_fast => 25_000,
            else => null,
        };
    }
};

/// Away from the 2.4 GHz Wi-Fi channels 1 to 6.
const channel = 25;
const listen_us = 10_000;
const pan = 0x1234;
/// A data frame from address 1 to the peer, address 3, which acknowledges it.
const poll_frame = [_]u8{ 0x61, 0x88, 0, 0x34, 0x12, 0x03, 0x00, 0x01, 0x00 } ++ "CXNR".*;

const Figures = struct {
    wakes: u32 = 0,
    acked: u32 = 0,
    no_ack: u32 = 0,
    not_sent: u32 = 0,
    /// Frames of the peer.
    received: u32 = 0,
    faults: u32 = 0,
    /// From the request to the acknowledgment or the last attempt.
    wake_sum_us: u64 = 0,
    wake_max_us: u32 = 0,
    sleep_refused: u32 = 0,
    lowest_free: usize = std.math.maxInt(usize),
};

const stack_paint = 0xa5;
var storage: [144 * 1024]u8 align(16) = undefined;
var heap: hal.radio.SharedHeap = undefined;
var radio: portable.Radio = .{};
var current: State = .off;
var figures: Figures = .{};
var phase: enum { waiting, sending, listening } = .waiting;
var phase_end_us: u64 = 0;
var woken_us: u64 = 0;

pub fn main() !void {
    heap = try .init(&storage);
    try hal.radio.attach_shared_heap(&heap);
    const gpa = heap.heap.allocator();
    try radio.init(gpa);
    const interface = radio.ieee802154_radio();
    interface.set_pan_id(pan);
    interface.set_short_address(1);
    try bench.run(gpa, std.enums.values(State));
}

fn now_us() u64 {
    return hal.time.get_time_since_boot().to_us();
}

pub fn enter(state: State) !void {
    const interface = radio.ieee802154_radio();
    interface.sleep() catch {};
    switch (state) {
        .off => try interface.disable(),
        .receiving => {
            try interface.enable();
            try interface.receive(channel);
        },
        else => {
            try interface.enable();
            try interface.sleep();
        },
    }
    current = state;
    phase = .waiting;
    phase_end_us = now_us() + (state.wake_period_us() orelse 0);
    // Drop what the last state left.
    poll();
    figures = .{};
}

pub fn poll() void {
    figures.lowest_free = @min(figures.lowest_free, heap.heap.free_heap());
    const interface = radio.ieee802154_radio();
    while (interface.poll()) |event| switch (event) {
        .rx => |rx| {
            if (std.mem.endsWith(u8, rx.bytes[0..@min(rx.bytes.len, 13)], "CXH3")) figures.received += 1;
        },
        .fault => figures.faults += 1,
        .tx_done => |done| if (phase == .sending) {
            const took: u32 = @truncate(now_us() - woken_us);
            switch (done.status) {
                .acked => figures.acked += 1,
                .no_ack => figures.no_ack += 1,
                else => figures.not_sent += 1,
            }
            figures.wake_sum_us += took;
            figures.wake_max_us = @max(figures.wake_max_us, took);
            interface.receive(channel) catch {};
            phase = .listening;
            phase_end_us = now_us() + listen_us;
        },
        else => {},
    };
    const period_us = current.wake_period_us() orelse return;
    const now = now_us();
    switch (phase) {
        .waiting => if (now >= phase_end_us) {
            woken_us = now;
            figures.wakes += 1;
            interface.transmit(&.{ .bytes = &poll_frame, .channel = channel }) catch {
                figures.not_sent += 1;
                phase = .listening;
                phase_end_us = now;
                return;
            };
            phase = .sending;
        },
        .sending => {},
        .listening => if (now >= phase_end_us) {
            interface.sleep() catch {
                figures.sleep_refused += 1;
                return;
            };
            phase = .waiting;
            // At least one Sleep that is long enough to give the status up.
            phase_end_us = @max(woken_us + period_us, now + 12_000);
        },
    }
}

/// Walk the heap's blocks (the layout is that of `hal/radio/tlsf.zig`).
pub fn heap_state() bench.HeapState {
    const free_bit = 1;
    const flags = 3;
    var state: bench.HeapState = .{ .live = 0, .free = 0, .largest = 0, .lowest_free = figures.lowest_free };
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    var block = heap.heap.base;
    while (true) {
        const word = @as(*const u32, @ptrFromInt(block + 4)).*;
        const size = word & ~@as(u32, flags);
        if (size == 0) return state;
        if (word & free_bit != 0) {
            state.free += size;
            state.largest = @max(state.largest, size);
        } else state.live += 1;
        block += 4 + size;
    }
}

/// One line for each task whose memory is in the heap, with the most of its stack that was in use.
fn report_stacks() void {
    const Task = hal.rtos.Task;
    const flags = 3;
    const header = 8;
    var block = heap.heap.base;
    while (true) {
        const word = @as(*const u32, @ptrFromInt(block + 4)).*;
        const size = word & ~@as(u32, flags);
        if (size == 0) return;
        const end = block + 4 + size;
        var at = std.mem.alignForward(usize, block + header, @alignOf(Task));
        // The allocation may be aligned more than the block is.
        while (word & 1 == 0 and at <= block + header + 16 and at + @sizeOf(Task) <= end) : (at += @alignOf(Task)) {
            const task: *const Task = @ptrFromInt(at);
            const start = @intFromPtr(task.stack.ptr);
            if (start <= at or start >= end or task.stack.len < 512 or task.stack.len > end - start) continue;
            const unused = std.mem.findNone(u8, task.stack, &.{stack_paint}) orelse task.stack.len;
            std.log.info("STACK task={s} size={d} used={d}", .{ task.name orelse "none", task.stack.len, task.stack.len - unused });
            break;
        }
        block = end;
    }
}

/// What the 802.15.4 radio did in a round or a trial.
pub fn report(round: u32) void {
    const f = figures;
    std.log.info("SHARE round={d} i154={t} wakes={d} acked={d} no_ack={d} not_sent={d} received={d} faults={d} mean_wake_us={d} longest_wake_us={d} sleep_refused={d}", .{
        round,
        current,
        f.wakes,
        f.acked,
        f.no_ack,
        f.not_sent,
        f.received,
        f.faults,
        f.wake_sum_us / @max(f.acked + f.no_ack + f.not_sent, 1),
        f.wake_max_us,
        f.sleep_refused,
    });
}

/// After the last round of a turn.
pub fn trials(round: u32) !void {
    for ([_]State{ .asleep, .sleepy, .sleepy_fast }) |state| {
        try enter(state);
        for (0..3) |_| try bench.scan_trial(@tagName(state));
        for (0..3) |_| try bench.join_trial(@tagName(state));
        report(round);
    }
    report_stacks();
}
