//! The BLE singleton's session fence, serialized with HCI admission.
pub const SessionGate = struct {
    pub const Generation = usize;
    generation: Generation = 0,
    admitted: usize = 0,
    open: bool = false,

    pub fn publish(self: *SessionGate) error{Busy}!Generation {
        if (self.open or self.admitted != 0 or self.generation == ~@as(Generation, 0) - 1)
            return error.Busy;
        self.generation += 1;
        self.open = true;
        return self.generation;
    }

    pub inline fn close(self: *SessionGate) void {
        self.open = false;
    }

    pub fn current(self: SessionGate, generation: Generation) bool {
        return self.open and generation == self.generation;
    }

    pub fn admit(self: *SessionGate, generation: Generation) error{NotEnabled}!void {
        if (!self.current(generation)) return error.NotEnabled;
        self.admitted += 1;
    }

    pub fn leave(self: *SessionGate) void {
        self.admitted -= 1;
    }
};

test "closing drains admitted work and stale generations cannot enter after restart" {
    const testing = @import("std").testing;
    var gate: SessionGate = .{};
    const old = try gate.publish();
    // Command, ACL and receive may all still own their session after closure.
    for (0..3) |_| try gate.admit(old);
    gate.close();
    try testing.expectError(error.NotEnabled, gate.admit(old));
    try testing.expectError(error.Busy, gate.publish());
    for (0..3) |_| gate.leave();
    const replacement = try gate.publish();
    try testing.expectError(error.NotEnabled, gate.admit(old));
    try gate.admit(replacement);
    gate.leave();
}

pub const DisableIdle = struct {
    protocol_busy: bool = false,
    current_entry: bool = false,
    queued_entry: bool = false,
    phy_busy: bool = false,
};

pub fn idle_for_disable(sample: DisableIdle) bool {
    return !sample.protocol_busy and !sample.current_entry and !sample.queued_entry and !sample.phy_busy;
}

pub const DisableDurations = struct {
    count: u32 = 0,
    min_ticks: u52 = 0,
    max_ticks: u52 = 0,

    pub fn observe(self: *DisableDurations, ticks: u52) void {
        self.min_ticks = if (self.count == 0) ticks else @min(self.min_ticks, ticks);
        self.max_ticks = @max(self.max_ticks, ticks);
        self.count +|= 1;
    }
};

test "BLE disable needs every idle observation and records both duration extremes" {
    const testing = @import("std").testing;
    try testing.expect(idle_for_disable(.{}));
    inline for (@typeInfo(DisableIdle).@"struct".field_names) |field| {
        var sample: DisableIdle = .{};
        @field(sample, field) = true;
        try testing.expect(!idle_for_disable(sample));
    }

    var durations: DisableDurations = .{};
    for ([_]u52{ 127, 112, 240, 129 }) |ticks| durations.observe(ticks);
    try testing.expectEqual(4, durations.count);
    try testing.expectEqual(112, durations.min_ticks);
    try testing.expectEqual(240, durations.max_ticks);
}

/// On failed drain, keep backing storage pinned and close each producer.
pub fn drain_hci(hardware: anytype, cutoff: anytype) error{Timeout}!void {
    while (true) {
        const drained = hardware.hci_quiet();
        if (!hardware.in_time(cutoff)) return error.Timeout;
        if (drained) return;
        hardware.wait(cutoff) catch {
            if (hardware.hci_quiet() and hardware.in_time(cutoff)) return;
            return error.Timeout;
        };
    }
}

test "an HCI drain past the backstop retains admitted backing state" {
    const testing = @import("std").testing;
    const Probe = struct {
        gate: SessionGate = .{},
        tick: u52 = 0,

        pub fn hci_quiet(self: *@This()) bool {
            return self.gate.admitted == 0;
        }
        pub fn in_time(self: *@This(), cutoff: u52) bool {
            return self.tick < cutoff;
        }
        pub fn wait(self: *@This(), _: u52) error{Timeout}!void {
            self.tick += 1;
        }
    };
    var probe: Probe = .{};
    const generation = try probe.gate.publish();
    try probe.gate.admit(generation);
    probe.gate.close();
    try testing.expectError(error.Timeout, drain_hci(&probe, 2));
    try testing.expectEqual(1, probe.gate.admitted);
    try testing.expectError(error.NotEnabled, probe.gate.admit(generation));
}

test "BLE drain rechecks readiness when no scheduler tick fits" {
    const Probe = struct {
        quiet: bool = false,
        pub fn hci_quiet(self: *@This()) bool {
            return self.quiet;
        }
        pub fn in_time(_: *@This(), _: u52) bool {
            return true;
        }
        pub fn wait(self: *@This(), _: u52) error{Timeout}!void {
            self.quiet = true;
            return error.Timeout;
        }
    };
    var probe: Probe = .{};
    try drain_hci(&probe, @as(u52, 1));
}
