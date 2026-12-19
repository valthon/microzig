//! Deterministic FROM_CPU receive interleavings. Test-only waits are bounded.
const std = @import("std");
const microzig = @import("microzig");
const multicore = microzig.hal.system.multicore;
const Word = std.atomic.Value(u32);
pub const reason: u32 = 32;
const wait_cycles = 32_000_000;
var armed: Word = .init(0);
var arrived: Word = .init(0);
var released: Word = .init(0);
var callbacks: Word = .init(0);
var failures: Word = .init(0);
var empty_snapshots: Word = .init(0);
var source_clear: Word = .init(0);
var published: Word = .init(0);
// Atomic fields also keep the timeout failure path defined if a held hook
// abandons its wait while the publisher is still updating the pair.
var payload_sequence: Word = .init(0);
var payload_inverse: Word = .init(0);

fn wait_for(word: *Word, minimum: u32) bool {
    const start = microzig.cpu.csr.cycle.read_raw();
    while (word.load(.acquire) < minimum) {
        if (microzig.cpu.csr.cycle.read_raw() -% start >= wait_cycles) return false;
    }
    return true;
}
fn pause_at(stage: u32) void {
    if (microzig.hal.system.core_id() != 1) return;
    if (armed.cmpxchgStrong(stage, 0, .acq_rel, .acquire) != null) return;
    arrived.store(stage, .release);
    if (!wait_for(&released, stage)) _ = failures.fetchAdd(1, .release);
}

pub const Probe = struct {
    pub fn before_clear() void {
        pause_at(1);
    }
    pub fn before_exchange() void {
        pause_at(2);
    }
    pub fn after_exchange(bits: u32) void {
        pause_at(3);
        if (microzig.hal.system.core_id() != 1) return;
        const clear = microzig.chip.peripherals.HP_SYS.HP_CPU_INT_FROM_CPU_1.read().HP_CPU_INT_FROM_CPU_1 == 0;
        source_clear.store(@intFromBool(clear), .release);
        if (bits == 0) _ = empty_snapshots.fetchAdd(1, .release);
    }
};

/// Chain from the application's core-local doorbell callback.
pub fn consume(bits: u32) void {
    if (microzig.hal.system.core_id() != 1 or bits & reason == 0) return;
    const sequence = published.load(.acquire);
    if (sequence != released.load(.acquire) * 2 or
        payload_sequence.load(.monotonic) != sequence or payload_inverse.load(.monotonic) != ~sequence)
        _ = failures.fetchAdd(1, .release);
    _ = callbacks.fetchAdd(1, .release);
}

fn publish(sequence: u32) void {
    payload_sequence.store(sequence, .monotonic);
    payload_inverse.store(~sequence, .monotonic);
    published.store(sequence, .release);
}

/// Call on core 0 after ordinary bidirectional traffic has drained.
pub fn run() bool {
    if (microzig.hal.system.core_id() != 0) return false;
    for (1..4) |number| {
        const stage: u32 = @intCast(number);
        const baseline = callbacks.load(.acquire);
        arrived.store(0, .release);
        publish(stage * 2 - 1);
        armed.store(stage, .release);
        multicore.notify_peer(reason) catch return false;
        if (!wait_for(&arrived, stage)) {
            released.store(stage, .release);
            return false;
        }
        // Core 1 is stopped at the selected receive boundary. Commit a new
        // payload and send the same bit again before releasing its hook.
        publish(stage * 2);
        multicore.notify_peer(reason) catch {
            released.store(stage, .release);
            return false;
        };
        released.store(stage, .release);
        const required: u32 = if (stage == 3) 2 else 1;
        if (!wait_for(&callbacks, baseline + required)) return false;
        // A set between clear and exchange can leave a harmless empty IRQ.
        // Drain it before arming after-exchange, so the next pause belongs to
        // the next reason snapshot rather than a previous empty delivery.
        if (!wait_for(&source_clear, 1)) return false;
    }
    // Assert only the hardware source: its reason word is empty. Receive must
    // clear it and suppress the application callback, including under late set.
    const callback_count = callbacks.load(.acquire);
    const empty_count = empty_snapshots.load(.acquire);
    multicore.io_fence();
    microzig.hal.system.CPU_Interrupt.cpu_interrupt_1.set_pending(true);
    if (!wait_for(&empty_snapshots, empty_count + 1)) return false;
    const settled_empty = empty_snapshots.load(.acquire);
    // No further sends: a stuck source would repeatedly retrigger empty IRQs.
    const start = microzig.cpu.csr.cycle.read_raw();
    while (microzig.cpu.csr.cycle.read_raw() -% start < 320_000) {}
    return failures.load(.acquire) == 0 and callbacks.load(.acquire) == callback_count and
        source_clear.load(.acquire) == 1 and empty_snapshots.load(.acquire) == settled_empty;
}
