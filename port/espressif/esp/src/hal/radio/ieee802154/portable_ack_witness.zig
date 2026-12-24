//! Host check that an ACK's notify, or the decision against it, comes before
//! everything else of its sample's settlement (esp-openthread.md proposal 17).
const std = @import("std");
const core = @import("portable_core.zig");

/// A register model calls `sample` at the end of each read, `watch` with the
/// batch of the settlement that follows, `check` in the calls that only the
/// ACK step makes, and `disturb` in the others.
pub const Witness = struct {
    state: ?*const core.State = null,
    batch: *const core.Actions = undefined,
    state_before: [@sizeOf(core.State)]u8 = undefined,
    batch_before: [@sizeOf(core.Actions)]u8 = undefined,
    disturbed: bool = false,
    /// Checks that found nothing done.
    clean: usize = 0,
    failure: ?Failure = null,

    pub const Failure = enum { not_sampled, called, state_changed, batch_changed };

    pub fn sample(self: *Witness, state: *const core.State) void {
        self.state = state;
        @memcpy(&self.state_before, std.mem.asBytes(state));
        self.disturbed = false;
    }

    pub fn watch(self: *Witness, batch: *const core.Actions) void {
        self.batch = batch;
        @memcpy(&self.batch_before, std.mem.asBytes(batch));
    }

    pub fn disturb(self: *Witness) void {
        self.disturbed = true;
    }

    pub fn check(self: *Witness) void {
        if (self.verdict()) |failure| {
            self.failure = self.failure orelse failure;
        } else self.clean += 1;
    }

    fn verdict(self: *Witness) ?Failure {
        const state = self.state orelse return .not_sampled;
        if (self.disturbed) return .called;
        // The step owns the ACK's buffer and the keys' counters.
        inline for (.{ &state.outgoing_ack, &state.extension().security.keys }) |owned| {
            const octets = std.mem.asBytes(owned);
            @memcpy(self.state_before[@intFromPtr(octets) - @intFromPtr(state) ..][0..octets.len], octets);
        }
        if (!std.mem.eql(u8, &self.state_before, std.mem.asBytes(state))) return .state_changed;
        if (!std.mem.eql(u8, &self.batch_before, std.mem.asBytes(self.batch))) return .batch_changed;
        return null;
    }
};
