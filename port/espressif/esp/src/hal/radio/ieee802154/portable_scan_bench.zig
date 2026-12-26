//! What the timed-launch bench keeps of an energy scan
//! (docs/design/esp-ieee802154.md, "Bench: GAP-scan"). The functions run in the
//! driver's interrupt and are inlined into its RAM code.
const std = @import("std");
const abort = @import("wire/abort.zig");

/// One scan, from its first piece to its last. Times are the radio clock's.
pub const Scan = struct {
    /// The scan's end time. It is fixed at admission, so it tells one scan from
    /// the next.
    end_us: u64,
    /// Just before the start commands of the first piece and of the last one.
    started_us: u64,
    last_started_us: u64,
    /// The driver's sample of the MAC with the last piece's terminal in it.
    ended_us: ?u64 = null,
    /// The pieces started, and those of them that the arbiter refused.
    pieces: u32 = 0,
    refused: u32 = 0,
    /// The programmed time of the pieces that completed.
    measured_us: u32 = 0,
    /// The last abort.
    abort: ?Abort = null,
    /// The longest time from a refused piece's start to the sample with its
    /// refusal.
    refusal_max_us: u32 = 0,
    /// The longest time from the sample with a piece's ED_DONE to the next
    /// piece's start command.
    restart_max_us: u32 = 0,
    /// CPU cycles in the radio interrupts that ended or started a piece.
    service_cycles: u64 = 0,
    service_max_cycles: u32 = 0,

    /// The programmed time of the piece that runs.
    running_us: ?u32 = null,
    /// The sample with the ED_DONE of the piece before.
    done_us: ?u64 = null,

    pub const Abort = struct {
        /// RX_ABORT_STATUS.
        reason: u8,
        /// After the piece's start.
        after_us: u32,
    };

    inline fn end_piece(self: *Scan, now: u64, reason: ?u8) void {
        const length = self.running_us.?;
        self.running_us = null;
        self.ended_us = now;
        if (reason) |code| {
            const after_us: u32 = @truncate(now -% self.last_started_us);
            self.abort = .{ .reason = code, .after_us = after_us };
            if (code == abort.ed_coex_reject) {
                self.refused += 1;
                self.refusal_max_us = @max(self.refusal_max_us, after_us);
            }
        } else {
            self.done_us = now;
            self.measured_us += length;
        }
    }
};

pub const Recorder = struct {
    /// The last scan. A CCA is recorded as a scan of one piece.
    scan: ?Scan = null,
    /// The CPU cycle count at the interrupt's entry.
    entered: u32 = 0,
    /// This interrupt ended or started a piece.
    served: bool = false,

    /// Just before the start command of a piece of `length_us`.
    pub inline fn start(self: *Recorder, now: u64, end_us: u64, length_us: u32) void {
        if (self.scan == null or self.scan.?.end_us != end_us)
            self.scan = .{ .end_us = end_us, .started_us = now, .last_started_us = now };
        const scan = &self.scan.?;
        if (scan.done_us) |done| scan.restart_max_us = @max(scan.restart_max_us, @as(u32, @truncate(now -% done)));
        scan.done_us = null;
        scan.last_started_us = now;
        scan.running_us = length_us;
        scan.pieces += 1;
        self.served = true;
    }

    /// A sample of the MAC during a measurement with ED_DONE, or with the
    /// abort `reason`, in it.
    pub inline fn end(self: *Recorder, now: u64, reason: ?u8) void {
        const scan = if (self.scan) |*scan| scan else return;
        // The same latch again, or a late one of a piece that has ended.
        if (scan.running_us == null) return;
        scan.end_piece(now, reason);
        self.served = true;
    }

    pub inline fn enter(self: *Recorder, cycles: u32) void {
        self.entered = cycles;
        self.served = false;
    }

    pub inline fn leave(self: *Recorder, cycles: u32) void {
        if (!self.served) return;
        const scan = if (self.scan) |*scan| scan else return;
        const spent = cycles -% self.entered;
        scan.service_cycles += spent;
        scan.service_max_cycles = @max(scan.service_max_cycles, spent);
    }
};

const expectEqual = std.testing.expectEqual;

test "a scan's record spans its pieces and the next scan starts a new one" {
    var recorder: Recorder = .{};
    recorder.start(1_000, 9_146, 1_008);
    recorder.end(2_130, null);
    // The final snapshot of a STOP can show the same latch again.
    recorder.end(2_150, null);
    recorder.start(2_170, 9_146, 1_008);
    recorder.end(2_200, abort.ed_coex_reject);
    recorder.start(3_260, 9_146, 1_520);
    recorder.end(4_900, null);
    const scan = recorder.scan.?;
    try expectEqual(@as(u64, 1_000), scan.started_us);
    try expectEqual(@as(u64, 3_260), scan.last_started_us);
    try expectEqual(@as(?u64, 4_900), scan.ended_us);
    try expectEqual(@as(u32, 3), scan.pieces);
    try expectEqual(@as(u32, 1), scan.refused);
    try expectEqual(@as(u32, 1_008 + 1_520), scan.measured_us);
    try expectEqual(@as(?Scan.Abort, .{ .reason = abort.ed_coex_reject, .after_us = 30 }), scan.abort);
    try expectEqual(@as(u32, 30), scan.refusal_max_us);
    // The hold after the refusal is no restart.
    try expectEqual(@as(u32, 40), scan.restart_max_us);

    recorder.start(20_000, 21_154, 1_008);
    recorder.end(20_050, abort.ed_abort);
    try expectEqual(@as(u32, 1), recorder.scan.?.pieces);
    try expectEqual(@as(?u64, 20_050), recorder.scan.?.ended_us);
    // An abort for another reason is no refusal.
    try expectEqual(@as(u32, 0), recorder.scan.?.refused);
    try expectEqual(@as(u8, abort.ed_abort), recorder.scan.?.abort.?.reason);
}

test "only the interrupts that serve a piece count as its service" {
    var recorder: Recorder = .{};
    // Started by the call, which is no interrupt.
    recorder.start(1_000, 9_146, 1_008);
    recorder.enter(100);
    recorder.leave(900);
    try expectEqual(@as(u64, 0), recorder.scan.?.service_cycles);
    recorder.enter(std.math.maxInt(u32) - 99);
    recorder.end(2_130, null);
    recorder.start(2_170, 9_146, 1_008);
    recorder.leave(6_900);
    recorder.enter(10_000);
    recorder.end(3_300, null);
    recorder.leave(13_000);
    try expectEqual(@as(u64, 10_000), recorder.scan.?.service_cycles);
    try expectEqual(@as(u32, 7_000), recorder.scan.?.service_max_cycles);
}
