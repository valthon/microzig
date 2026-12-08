//! Single-block AES-128 on the nRF52840 (Product Specification v1.11, §6.7).
const std = @import("std");
const builtin = @import("builtin");
const microzig = @import("microzig");
const compatibility = @import("compatibility.zig");

pub const Block = [16]u8;
pub const Error = error{ EncryptionFailed, Timeout };

const DmaBlock = extern struct {
    key: Block align(4),
    cleartext: Block,
    ciphertext: Block = undefined,
};
const attempts = 3;
// Software fault budget. ECB electrical specification gives 7.2 µs max per block.
const poll_checks = 1024;

/// Encrypts one block in AES byte order. Errors are possible only without BLE,
/// where foreground and maskable interrupt callers can share direct ECB.
/// With BLE, MPSL must be initialized. This uses MPSL's synchronous ECB
/// service from serialized foreground or the masked resolver in a RADIO grant,
/// as Nordic's 802.15.4 ECB accelerator does (nrfxlib, KRKNWK-18576).
pub fn encrypt_block(key: *const Block, cleartext: *const Block) Error!Block {
    if (compatibility.chip != .nrf52840) compatibility.unsupported_chip("ECB");
    if (microzig.options.hal.ble) {
        const mpsl = @import("nrf_sdc");
        var data: DmaBlock = .{ .key = key.*, .cleartext = cleartext.* };
        defer std.crypto.secureZero(u8, std.mem.asBytes(&data));
        // mpsl_ecb.h guarantees ciphertext on return and defaults to big-endian order.
        mpsl.mpsl_ecb_block_encrypt_extended(&data.key, &data.cleartext, &data.ciphertext, mpsl.MPSL_ECB_CLEARTEXT_IN_LOCAL_RAM);
        return data.ciphertext;
    }

    var data: DmaBlock = .{ .key = key.*, .cleartext = cleartext.* };
    defer std.crypto.secureZero(u8, std.mem.asBytes(&data));
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    try encrypt_direct(microzig.chip.peripherals.ECB, &data);
    return data.ciphertext;
}

fn encrypt_direct(regs: anytype, data: *DmaBlock) Error!void {
    regs.ECBDATAPTR.write_raw(@truncate(@intFromPtr(data)));
    defer regs.ECBDATAPTR.write_raw(0);
    for (0..attempts) |_| {
        regs.EVENTS_ENDECB.write_raw(0);
        regs.EVENTS_ERRORECB.write_raw(0);
        dma_barrier();
        regs.TASKS_STARTECB.write_raw(1);
        if (wait_for_event(regs)) {
            if (regs.EVENTS_ERRORECB.raw != 0) continue;
            dma_barrier();
            return;
        }
        // STOPECB aborts an active operation and raises ERRORECB. Keep the
        // DMA storage live until an abort or completion is confirmed.
        regs.TASKS_STOPECB.write_raw(1);
        if (!wait_for_event(regs)) @panic("ECB did not release its DMA buffer");
        return error.Timeout;
    }
    return error.EncryptionFailed;
}

fn wait_for_event(regs: anytype) bool {
    for (0..poll_checks) |_| {
        if (regs.EVENTS_ENDECB.raw != 0 or regs.EVENTS_ERRORECB.raw != 0) return true;
    }
    return false;
}

inline fn dma_barrier() void {
    if (!builtin.is_test) asm volatile ("dmb" ::: .{ .memory = true });
}

const Fixture = struct {
    const mmio = @import("serial_test_mmio");
    var regs: @import("serial_chip").types.peripherals.ECB = undefined;
    var remaining_errors: usize = 0;
    var starts: usize = 0;
    var stops: usize = 0;
    var stall: bool = false;

    fn reset(errors: usize, should_stall: bool) void {
        regs = std.mem.zeroes(@TypeOf(regs));
        regs.EVENTS_ENDECB.raw = 1;
        regs.EVENTS_ERRORECB.raw = 1;
        remaining_errors = errors;
        starts = 0;
        stops = 0;
        stall = should_stall;
        mmio.on_write = observe_write;
    }

    fn observe_write(addr: *volatile u32, value: u32) void {
        if (value != 1) return;
        if (addr == &regs.TASKS_STARTECB.raw) {
            std.debug.assert(regs.EVENTS_ENDECB.raw == 0 and regs.EVENTS_ERRORECB.raw == 0);
            starts += 1;
            if (stall) return;
            if (remaining_errors != 0) {
                remaining_errors -= 1;
                regs.EVENTS_ERRORECB.raw = 1;
            } else {
                regs.EVENTS_ENDECB.raw = 1;
            }
        } else if (addr == &regs.TASKS_STOPECB.raw) {
            stops += 1;
            regs.EVENTS_ERRORECB.raw = 1;
        }
    }
};

test "ECB clears stale events and retries through the last attempt" {
    Fixture.reset(attempts - 1, false);
    var data: DmaBlock = .{ .key = @splat(0), .cleartext = @splat(0) };
    try encrypt_direct(&Fixture.regs, &data);
    try std.testing.expectEqual(attempts, Fixture.starts);
    try std.testing.expectEqual(0, Fixture.stops);
    try std.testing.expectEqual(0, Fixture.regs.ECBDATAPTR.raw);
}

test "ECB reports exhausted retries and releases DMA on a stalled block" {
    var data: DmaBlock = .{ .key = @splat(0), .cleartext = @splat(0) };
    Fixture.reset(attempts, false);
    try std.testing.expectError(error.EncryptionFailed, encrypt_direct(&Fixture.regs, &data));
    try std.testing.expectEqual(attempts, Fixture.starts);
    try std.testing.expectEqual(0, Fixture.regs.ECBDATAPTR.raw);

    Fixture.reset(0, true);
    try std.testing.expectError(error.Timeout, encrypt_direct(&Fixture.regs, &data));
    try std.testing.expectEqual(1, Fixture.starts);
    try std.testing.expectEqual(1, Fixture.stops);
    try std.testing.expectEqual(0, Fixture.regs.ECBDATAPTR.raw);
}
