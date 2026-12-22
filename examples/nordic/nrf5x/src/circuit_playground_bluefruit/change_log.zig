//! State changes waiting to be reported.
const std = @import("std");

/// The caller serializes access, for example with a critical section when an
/// interrupt records changes.
pub fn ChangeLog(comptime State: type, comptime capacity: usize) type {
    return struct {
        const Self = @This();

        pub const Change = struct {
            state: State,
            /// Changes discarded between the previous report and this one.
            missed: u32,
        };

        entries: [capacity]State = undefined,
        head: usize = 0,
        len: usize = 0,
        missed: u32 = 0,

        /// Add a change. A full log discards its oldest change, so the last
        /// entry is always the current state.
        pub fn record(self: *Self, state: State) void {
            if (self.len == capacity) {
                self.head = (self.head + 1) % capacity;
                self.len -= 1;
                self.missed +|= 1;
            }
            self.entries[(self.head + self.len) % capacity] = state;
            self.len += 1;
        }

        /// Remove the oldest change.
        pub fn take(self: *Self) ?Change {
            if (self.len == 0) return null;
            const change: Change = .{ .state = self.entries[self.head], .missed = self.missed };
            self.head = (self.head + 1) % capacity;
            self.len -= 1;
            self.missed = 0;
            return change;
        }

        /// Discard everything and report `state` first, for a new listener.
        pub fn restart(self: *Self, state: State) void {
            self.* = .{};
            self.record(state);
        }
    };
}

test "a press and release during blocked output are both reported in order" {
    var log: ChangeLog(bool, 4) = .{};
    log.record(true);
    log.record(false);
    try std.testing.expectEqual(true, log.take().?.state);
    try std.testing.expectEqual(false, log.take().?.state);
    try std.testing.expectEqual(null, log.take());
}

test "a full log keeps the newest changes and counts the discarded ones" {
    var log: ChangeLog(u8, 3) = .{};
    for (1..6) |state| log.record(@intCast(state));
    const first = log.take().?;
    try std.testing.expectEqual(3, first.state);
    try std.testing.expectEqual(2, first.missed);
    log.record(6);
    for (4..7) |state| {
        const change = log.take().?;
        try std.testing.expectEqual(state, change.state);
        try std.testing.expectEqual(0, change.missed);
    }
    try std.testing.expectEqual(null, log.take());
}

test "a new listener starts at the current state" {
    var log: ChangeLog(u8, 2) = .{};
    for (1..5) |state| log.record(@intCast(state));
    log.restart(4);
    try std.testing.expectEqual(4, log.take().?.state);
    try std.testing.expectEqual(null, log.take());
}
