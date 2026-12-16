//! Startup state shared between portable Enable and the cold peer transaction.
//! The common radio serializes updates. Reset callbacks observe it under mask.
const microzig = @import("microzig");
const osi = @import("osi.zig");
const Cutoff = @import("ieee802154_coex.zig").Cutoff;
const callbacks = @import("callback_context.zig");
const rtos = @import("../rtos.zig");
const Mailbox = @import("coex_lifecycle_mailbox.zig").Mailbox;
const clock = @import("ieee802154_coex.zig").public_ticks;

pub const selected = @import("radios.zig").ieee802154_coex_selected;
const pause = @import("ieee802154_pause.zig");

pub fn pause_transition_available_locked() bool {
    return state.peer == .idle and rf_transition.is_idle();
}

pub var mutex: if (callbacks.host_test) microzig.radio_test.Mutex else rtos.Mutex = .{};
// Serialize warm Wi-Fi entry with portable RF retirement. PHY callbacks use
// their own lock and can run while this task-owned transaction is held.
pub var rf_transition: @import("../rtos.zig").Mutex = .{};
pub fn unlock_rf_transition() void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    rf_transition.unlock();
    pause.signal_locked();
}

var state: Admission = .{};
var lifecycle_owner: ?*rtos.Task = null;
var mailbox: Mailbox = .{};
const acknowledgement_ticks = 10_000 * 16;

/// Update the owner in the same critical section as the portable route claim.
pub fn set_owner_locked(owner: ?*rtos.Task) void {
    if (owner == null) mailbox.cancel_pending();
    lifecycle_owner = owner;
}

pub fn needs_owner() bool {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    const owner = lifecycle_owner orelse return false;
    return owner != callbacks.current_task();
}

pub fn run_on_owner(comptime action: anytype, args: anytype) @typeInfo(@TypeOf(action)).@"fn".return_type.? {
    const Result = @typeInfo(@TypeOf(action)).@"fn".return_type.?;
    const Invocation = struct {
        args: @TypeOf(args),
        result: Result = undefined,

        fn run(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.result = @call(.auto, action, self.args);
        }
    };
    if (callbacks.active()) return error.WouldBlock;
    var invocation: Invocation = .{ .args = args };
    const token = blk: {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        const owner = lifecycle_owner orelse break :blk null;
        if (owner == callbacks.current_task()) break :blk null;
        break :blk try mailbox.submit(.{ .run = Invocation.run, .context = &invocation }, (try clock()) +% acknowledgement_ticks);
    };
    const id = token orelse return @call(.auto, action, args);
    while (true) {
        {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            switch (mailbox.collect(id, clock() catch null)) {
                .cancelled => return error.Timeout,
                .completed => return invocation.result,
                .pending, .accepted => {},
            }
        }
        rtos.sleep(.from_ticks(1));
    }
}

pub fn service_owner() void {
    if (callbacks.active()) return;
    const accepted = blk: {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        if (lifecycle_owner != callbacks.current_task()) return;
        break :blk mailbox.accept(clock() catch null) orelse return;
    };
    accepted.request.run(accepted.request.context);
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    mailbox.finish(accepted.token);
}

pub fn start_live_peer() error{Busy}!void {
    mutex.lock();
    defer mutex.unlock();
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    try claim_live_peer_locked();
}

pub fn claim_live_peer_locked() error{Busy}!void {
    try check_peer_context();
    try state.begin_transition();
}

fn check_peer_context() error{Busy}!void {
    if (lifecycle_owner) |task| if (task != callbacks.current_task()) return error.Busy;
}

/// Permit the blob's reset hooks until the park backstop.
pub fn allow_reset(backstop: Cutoff) linksection(".iram1.esp154") void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    state.reset_backstop = backstop;
}

pub fn revoke_reset() void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    state.reset_backstop = null;
}

pub fn transition_pending() bool {
    return state.peer == .starting;
}

pub fn settle_peer(outcome: Admission.Outcome) void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    state.finish_peer(outcome);
    pause.signal_transition_finished_locked();
}

/// Called only by the Wi-Fi owner after verified teardown, under the IRQ mask.
pub fn finish_wifi_teardown_locked() void {
    if (osi.wifi_init_fenced()) osi.reopen_wifi_producers_locked();
    state.finish_wifi_rollback();
    pause.signal_transition_finished_locked();
}

pub inline fn reset_permitted(now: Cutoff) bool {
    return state.reset_permitted(now);
}

pub fn start_portable() error{Busy}!void {
    mutex.lock();
    defer mutex.unlock();
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    try state.begin_portable();
}

pub fn finish_portable() void {
    mutex.lock();
    defer mutex.unlock();
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    state.finish_portable();
}

pub const Release = struct {
    pub fn commit(_: Release) void {
        @import("../radio.zig").deinit_verified();
    }
};

pub fn admit_release() error{WouldBlock}!Release {
    if (callbacks.active()) return error.WouldBlock;
    return .{};
}

pub const Admission = struct {
    portable_held: bool = false,
    reset_backstop: ?Cutoff = null,
    peer: enum { idle, starting, wifi_rollback } = .idle,

    pub const Outcome = enum { idle, wifi_rollback };

    pub fn begin_peer(self: *Admission) error{Busy}!void {
        if (self.portable_held) return error.Busy;
        try self.begin_transition();
    }

    pub fn begin_transition(self: *Admission) error{Busy}!void {
        if (self.peer != .idle) return error.Busy;
        self.peer = .starting;
    }

    pub fn finish_peer(self: *Admission, outcome: Outcome) void {
        self.reset_backstop = null;
        self.peer = switch (outcome) {
            .idle => .idle,
            .wifi_rollback => .wifi_rollback,
        };
    }

    pub fn finish_wifi_rollback(self: *Admission) void {
        if (self.peer == .wifi_rollback) self.peer = .idle;
    }

    pub fn begin_portable(self: *Admission) error{Busy}!void {
        if (self.portable_held or self.peer != .idle) return error.Busy;
        self.portable_held = true;
    }

    pub fn finish_portable(self: *Admission) void {
        self.portable_held = false;
    }

    pub inline fn reset_permitted(self: Admission, now: Cutoff) bool {
        const backstop = self.reset_backstop orelse return false;
        return self.peer == .starting and now.before(backstop);
    }
};

test "portable and cold peer exclude each other through verified retirement" {
    const testing = @import("std").testing;
    var admission: Admission = .{};
    try admission.begin_portable();
    try testing.expectError(error.Busy, admission.begin_peer());
    admission.finish_portable();
    try admission.begin_peer();
    admission.reset_backstop = @fromBackingInt(10);
    try testing.expect(admission.reset_permitted(@fromBackingInt(9)));
    try testing.expect(!admission.reset_permitted(@fromBackingInt(10)));
    try testing.expectError(error.Busy, admission.begin_portable());
    admission.finish_peer(.idle);
    try testing.expect(!admission.reset_permitted(@fromBackingInt(9)));
    try admission.begin_portable();
    admission.finish_portable();
}

test "verified Wi-Fi retirement releases only its recoverable transition" {
    const testing = @import("std").testing;
    var admission: Admission = .{};
    try admission.begin_transition();
    admission.reset_backstop = @fromBackingInt(20);
    admission.finish_peer(.wifi_rollback);
    try testing.expect(!admission.reset_permitted(@fromBackingInt(19)));
    try testing.expectError(error.Busy, admission.begin_transition());
    try testing.expectError(error.Busy, admission.begin_portable());
    admission.finish_wifi_rollback();
    try admission.begin_portable();
    admission.finish_portable();
}

test {
    _ = @import("association_episode.zig");
}
