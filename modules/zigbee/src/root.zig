const std = @import("std");
const drivers = @import("drivers");
const owner = @import("owner.zig");
const radio = @import("radio.zig");
const crypto = @import("crypto.zig");
const Alarms = @import("alarm.zig").Alarms;

pub const c = @import("c");
pub const datasets = @import("datasets.zig");
pub const FatalReason = radio.FatalReason;
pub const Aes = crypto.Aes;
pub const Entropy = crypto.Entropy;

comptime {
    _ = @import("platform.zig");
}

pub const Config = struct {
    Datasets: type,
};

pub fn Node(comptime config: Config) type {
    return struct {
        const Self = @This();

        pub const Options = struct {
            allocator: std.mem.Allocator,
            radio: radio.Radio,
            clock: drivers.base.ClockDevice,
            flash: config.Datasets.Flash,
            entropy: Entropy,
            eui64: [8]u8,
            aes: ?Aes = null,
            fatal: radio.Fatal,
        };

        owner_state: owner.Owner,
        store: config.Datasets,

        /// The node and radio handles must stay at stable addresses until deinit.
        pub fn init(self: *Self, options: Options) error{ Busy, Unsupported, CoreInit }!void {
            if (owner.active.load(.acquire) != null) return error.Busy;
            self.owner_state = .{
                .radio = undefined,
                .alarms = .{ .clock = options.clock },
                .heap = .{ .allocator = options.allocator },
                .datasets = config.Datasets.callbacks(&self.store),
                .entropy = options.entropy,
                .aes = options.aes,
            };
            try self.owner_state.radio.init(options.radio, options.fatal, options.eui64);
            self.store = .{};
            self.store.init(options.flash) catch self.owner_state.radio.fail(.store);
            owner.active.store(&self.owner_state, .release);
            options.radio.set_notify(.{ .context = &self.owner_state, .call = owner.Owner.notify });
            errdefer {
                self.owner_state.radio.disable();
                options.radio.set_notify(null);
                owner.active.store(null, .release);
                self.store.deinit();
            }
            if (c.ezb_core_init() != c.EZB_ERR_NONE) return error.CoreInit;
        }

        /// Call in the common foreground context. To stop an active core, call
        /// ezb_core_deinit first so it can retire its MAC operations.
        pub fn deinit(self: *Self) error{Busy}!void {
            if (owner.active.load(.acquire) != &self.owner_state or
                self.owner_state.processing or self.owner_state.radio.phase != .disabled) return error.Busy;
            c.ezb_core_deinit();
            self.owner_state.radio.radio.set_notify(null);
            owner.active.store(null, .release);
            self.store.deinit();
        }

        pub fn process(self: *Self) void {
            const state = &self.owner_state;
            if (owner.active.load(.acquire) != state or state.processing) return;
            state.processing = true;
            defer state.processing = false;
            _ = state.wake.swap(false, .acquire);
            state.radio.process();
            state.alarms.process({}, alarm_fired);
            c.ezb_tasklet_process();
        }

        /// Next deadline on the ClockDevice clock, in microseconds.
        pub fn next_deadline(self: *const Self) ?u64 {
            const state = &self.owner_state;
            if (owner.active.load(.acquire) != state) return null;
            if (state.wake.load(.acquire)) return state.alarms.now_us();
            const alarm_deadline = state.alarms.next_deadline();
            const radio_deadline = state.radio.next_deadline() orelse return alarm_deadline;
            const remaining = radio_deadline -| state.radio.radio.now_us();
            const converted = state.alarms.now_us() +| remaining;
            return @min(converted, alarm_deadline orelse converted);
        }

        /// Peak bytes allocated through the C heap, including allocation headers.
        pub fn heap_peak(self: *const Self) usize {
            return self.owner_state.heap.peak.load(.monotonic);
        }

        pub fn heap_failures(self: *const Self) usize {
            return self.owner_state.heap.failures.load(.monotonic);
        }

        pub fn radio_faults(self: *const Self) u32 {
            return self.owner_state.radio.faults;
        }
    };
}

fn alarm_fired(_: void, kind: Alarms.Kind) void {
    switch (kind) {
        .milli => c.ezb_plat_signal_milli_alarm_fired(),
        .micro => c.ezb_plat_signal_micro_alarm_fired(),
    }
}

extern fn microzig_zigbee_check_core_crypto() c_int;

/// Bench fixture over the pinned core's weak ECDH hooks and the same PSA
/// configuration used by the node. Run in foreground before starting a stack.
pub fn check_crypto(
    allocator: std.mem.Allocator,
    entropy: Entropy,
    aes: ?Aes,
    fatal: radio.Fatal,
) error{Busy}!c_int {
    if (owner.active.load(.acquire) != null) return error.Busy;
    var state: owner.Owner = .{
        .radio = undefined,
        .alarms = undefined,
        .heap = .{ .allocator = allocator },
        .datasets = undefined,
        .entropy = entropy,
        .aes = aes,
        .crypto_test_fatal = fatal,
    };
    owner.active.store(&state, .release);
    defer owner.active.store(null, .release);
    return microzig_zigbee_check_core_crypto();
}
