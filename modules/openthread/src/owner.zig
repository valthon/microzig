//! Foreground routing for OpenThread platform calls.
const c = @import("c");
const options = @import("openthread_options");
const std = @import("std");
const Adapter = @import("radio.zig").Adapter;
const ClockDevice = @import("microzig").drivers.base.ClockDevice;

pub const is_rcp = options.role == .rcp;
pub const has_csl = options.csl;

pub const Entropy = *const fn (buffer: []u8) error{EntropyUnavailable}!void;
pub const Aes = *const fn (key: *const [16]u8, input: *const [16]u8, output: *[16]u8) anyerror!void;
pub const SarEntropy = *const fn (on: bool) bool;

pub const Settings = struct {
    ptr: *anyopaque,
    get: *const fn (*anyopaque, u16, c_int, ?[]u8, ?*u16) anyerror!void,
    set: *const fn (*anyopaque, u16, []const u8) anyerror!void,
    add: *const fn (*anyopaque, u16, []const u8) anyerror!void,
    delete: *const fn (*anyopaque, u16, c_int) anyerror!void,
    wipe: *const fn (*anyopaque) anyerror!void,
};

pub const Owner = struct {
    radio: *Adapter,
    clock: ClockDevice,
    entropy: Entropy,
    aes: if (is_rcp) Aes else ?Aes,
    settings: if (is_rcp) void else Settings,
    instance: ?*c.otInstance = null,
    border_router: if (options.border_router) ?*anyopaque else void = if (options.border_router) null else {},
    next: ?*Owner = null,
    slot: u3 = 0,
    pending: std.atomic.Value(bool) = .init(false),
    alarms: [2]?Alarm = .{ null, null },

    pub fn now_us(self: *const Owner) u64 {
        return self.clock.get_time_since_boot().to_us();
    }
};

pub const Alarm = struct {
    /// Absolute deadline in alarm ticks since boot.
    deadline: u64,

    /// OpenThread `alarm-milli.h`/`alarm-micro.h`: fire `duration` ticks
    /// after `start`, a 32-bit time that may lie behind or ahead of now. The
    /// start is placed once, at arming, within half the counter range of
    /// `now` (ticks since boot), as OpenThread's own time comparisons do.
    pub fn arm(now: u64, start: u32, duration: u32) Alarm {
        const offset: i32 = @bitCast(start -% @as(u32, @truncate(now)));
        const target = @as(i128, now) + offset + duration;
        return .{ .deadline = @intCast(@max(target, 0)) };
    }

    pub fn remaining(self: Alarm, now: u64) u64 {
        return self.deadline -| now;
    }
};

// These pointers are used exclusively in the common foreground context.
var owners: ?*Owner = null;
var active: ?*Owner = null;

pub fn claim(owner: *Owner) error{Busy}!usize {
    if (active != null) return error.Busy;
    if (owners != null and !options.multiple_instances) return error.Busy;
    var occupied: u8 = 0;
    var cursor = owners;
    while (cursor) |other| : (cursor = other.next) {
        if (other == owner) return error.Busy;
        occupied |= @as(u8, 1) << other.slot;
    }
    const slot = @ctz(~occupied);
    if (slot >= 3) return error.Busy;
    return slot;
}

pub fn attach(owner: *Owner) void {
    owner.next = owners;
    owners = owner;
}

pub fn detach(owner: *Owner) void {
    var link = &owners;
    while (link.*) |candidate| : (link = &candidate.next) {
        if (candidate == owner) {
            link.* = candidate.next;
            return;
        }
    }
    unreachable;
}

pub const Scope = struct {
    previous: ?*Owner,

    pub fn leave(self: Scope) void {
        active = self.previous;
    }
};

pub fn enter(owner: *Owner) Scope {
    const scope: Scope = .{ .previous = active };
    active = owner;
    return scope;
}

pub fn current() *Owner {
    return active orelse if (!options.multiple_instances) owners orelse @panic("OpenThread has no owner") else @panic("enter the node's scope before calling a context-free OpenThread API");
}

pub fn from(instance: *c.otInstance) *Owner {
    var cursor = owners;
    while (cursor) |candidate| : (cursor = candidate.next) {
        if (candidate.instance == instance) return candidate;
    }
    // The constructor calls platform functions before returning its instance.
    if (active) |candidate| {
        if (candidate.instance == null) {
            candidate.instance = instance;
            return candidate;
        }
    }
    @panic("OpenThread instance has no owner");
}

pub fn adapter_from(instance: *c.otInstance) *Adapter {
    return from(instance).radio;
}

extern fn microzig_ot_store(instance: *c.otInstance) void;

extern fn microzig_ot_frame_counter(instance: *c.otInstance) u32;

/// The next MAC frame counter, as far as OpenThread knows.
pub fn frame_counter(instance: *c.otInstance) u32 {
    return microzig_ot_frame_counter(instance);
}

/// Store the network state, with its frame counter reserved ahead.
pub fn store(instance: *c.otInstance) void {
    microzig_ot_store(instance);
}
