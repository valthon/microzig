//! One-shot board evidence for bounded SPSC payload publication in both directions.
//! Each core publishes once; storage is retained until reset and never reused.
const std = @import("std");
const microzig = @import("microzig");
const multicore = microzig.hal.system.multicore;
const Word = std.atomic.Value(u32);
const capacity = 64;
pub const reason: u32 = 4;
const Entry = struct { sequence: u32, payload: u32 };
const Queue = struct {
    entries: [capacity]Entry = undefined,
    published: Word = .init(0),
    consumed: Word = .init(0),
    claimed: Word = .init(0),
    errors: Word = .init(0),
};
// Index is the producer core: queue 0 is consumed by core 1 and vice versa.
var queues = [_]Queue{ .{}, .{} };

fn payload(core: u1, sequence: u32) u32 {
    return (sequence *% 0x9e37_79b9) ^ (if (core == 0) @as(u32, 0x1357_9bdf) else 0x2468_ace0);
}

/// Invoke once on each core after accepted-ready. The peer may drain during
/// publication; release indices publish only fully written, immutable entries.
pub fn publish() void {
    const core = microzig.hal.system.core_id();
    const queue = &queues[core];
    if (queue.claimed.swap(1, .acq_rel) != 0) {
        _ = queue.errors.fetchAdd(1, .release);
        return;
    }
    for (0..capacity) |index| {
        const sequence: u32 = @intCast(index + 1);
        queue.entries[index] = .{ .sequence = sequence, .payload = payload(core, sequence) };
        queue.published.store(sequence, .release);
        multicore.notify_peer(reason) catch {
            _ = queue.errors.fetchAdd(1, .release);
            return;
        };
    }
    queue.claimed.store(2, .release);
}

/// Doorbell callback: one bounded snapshot, at most 64 immutable entries.
/// A later publication asserts the source again; no ISR wait is needed.
pub fn consume(bits: u32) void {
    if (bits & reason == 0) return;
    const producer = microzig.hal.system.core_id() ^ 1;
    const queue = &queues[producer];
    const published = queue.published.load(.acquire);
    var index = queue.consumed.load(.monotonic);
    if (published > capacity or index > published) {
        _ = queue.errors.fetchAdd(1, .release);
        return;
    }
    while (index < published) : (index += 1) {
        const entry = queue.entries[index];
        const sequence = index + 1;
        if (entry.sequence != sequence or entry.payload != payload(producer, sequence))
            _ = queue.errors.fetchAdd(1, .release);
    }
    queue.consumed.store(index, .release);
}

/// Core 0 may poll with its own finite deadline; this function never waits.
pub fn passed() bool {
    for (&queues) |*queue| {
        if (queue.claimed.load(.acquire) != 2) return false;
        if (queue.consumed.load(.acquire) != capacity or queue.errors.load(.acquire) != 0) return false;
    }
    return true;
}
