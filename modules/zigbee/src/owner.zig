//! Context-free SDK hooks route through one stationary node. Only the wake
//! bit and the C heap's counters are touched outside the foreground.
const std = @import("std");
const Adapter = @import("radio.zig").Adapter;
const FatalReason = @import("radio.zig").FatalReason;
const Fatal = @import("radio.zig").Fatal;
const FaultKinds = @import("radio.zig").FaultKinds;
const Alarms = @import("alarm.zig").Alarms;
const Heap = @import("heap.zig").Heap;
const crypto = @import("crypto.zig");

pub const Dataset = struct {
    ptr: *anyopaque,
    get: *const fn (*anyopaque, u16, c_int, ?[*]u8, ?*u16) anyerror!void,
    set: *const fn (*anyopaque, u16, []const u8) anyerror!void,
    add: *const fn (*anyopaque, u16, []const u8) anyerror!void,
    delete: *const fn (*anyopaque, u16, c_int) anyerror!void,
    wipe: *const fn (*anyopaque) anyerror!void,
};

pub const Owner = struct {
    radio: Adapter,
    alarms: Alarms,
    heap: Heap,
    datasets: Dataset,
    entropy: crypto.Entropy,
    aes: ?crypto.Aes,
    crypto_test_fatal: ?Fatal = null,
    wake: std.atomic.Value(bool) = .init(false),
    processing: bool = false,
    /// The `esp_backend.Backend` the core's context-free ZCL, APS and signal
    /// callbacks route to, between its `configure` and `deinit`.
    backend: ?*anyopaque = null,

    pub const AssertionSite = struct { file: []const u8, line: c_int };

    pub fn fail(self: *Owner, reason: FatalReason, site: ?AssertionSite) noreturn {
        const faults: FaultKinds = if (self.crypto_test_fatal == null) self.radio.prepare_fatal() else .{};
        if (site) |location|
            std.log.scoped(.zigbee).err("assertion at {s}:{d}", .{ location.file, location.line });
        (self.crypto_test_fatal orelse self.radio.fatal)(reason, faults);
    }

    pub fn notify(context: ?*anyopaque) void {
        const self: *Owner = @ptrCast(@alignCast(context.?));
        self.wake.store(true, .release);
    }
};

pub var active: std.atomic.Value(?*Owner) = .init(null);

pub fn current() *Owner {
    return active.load(.acquire) orelse @panic("Zigbee platform has no active node");
}
