const std = @import("std");
const drivers = @import("drivers");
const owner = @import("owner.zig");
const radio = @import("radio.zig");
const crypto = @import("crypto.zig");
const Alarms = @import("alarm.zig").Alarms;

pub const c = @import("c");
pub const datasets = @import("datasets.zig");
pub const FatalReason = radio.FatalReason;
pub const FaultCounts = radio.FaultCounts;
pub const FaultKinds = radio.FaultKinds;
pub const Aes = crypto.Aes;
pub const Entropy = crypto.Entropy;

// The portable application layer (docs/design/zigbee-api.md).
const device = @import("device.zig");
const application = @import("application.zig");
const esp_backend = @import("esp_backend.zig");
pub const zcl = @import("zcl.zig");
pub const testing = @import("testing.zig");
pub const Device = device.Device;
pub const Endpoint = device.Endpoint;
pub const ClusterInstance = device.ClusterInstance;
pub const Role = device.Role;
pub const Profile = device.Profile;
pub const AttributeKey = device.AttributeKey;
pub const Application = application.Application;
pub const ApplicationOptions = application.Options;
pub const Stack = application.Stack;
pub const EndDeviceTimeout = application.EndDeviceTimeout;
pub const Commissioning = application.Commissioning;
pub const CommissionRequest = application.CommissionRequest;
pub const CommissionStep = application.CommissionStep;
pub const Phase = application.Phase;
pub const Counters = application.Counters;
pub const NetworkInfo = application.NetworkInfo;
pub const NetworkEvent = application.NetworkEvent;
pub const BdbStatus = application.BdbStatus;
pub const ApsStatus = application.ApsStatus;
pub const Address = application.Address;
pub const Destination = application.Destination;
pub const SendId = application.SendId;
pub const Sent = application.Sent;
pub const Outcome = application.Outcome;
pub const CommandRequest = application.CommandRequest;
pub const Origin = application.Origin;
pub const AttributeChange = application.AttributeChange;
pub const Response = application.Response;
pub const Report = application.Report;
/// The ESP backend of `Application` (docs/design/zigbee-api.md table 7).
pub const esp = struct {
    pub const Backend = esp_backend.Backend;
};
/// The backend contract (table 7), for backends outside this package.
pub const backend = struct {
    pub const Sink = application.Sink;
    pub const Signal = application.Signal;
    pub const Result = application.Result;
    pub const Indication = application.Indication;
    pub const Confirmation = application.Confirmation;
    pub const Match = application.Match;
    pub const SendRequest = application.SendRequest;
    pub const ReportRequest = application.ReportRequest;
};

comptime {
    _ = @import("platform.zig");
}

pub const Config = struct {
    Datasets: type,
};

const Status = struct {
    radio_faults: u32,
    heap_peak_bytes: usize,
    heap_failures: usize,
    fault_kinds: FaultKinds,

    pub fn format(self: Status, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("Zigbee radio_faults={d} heap_peak_bytes={d} heap_failures={d} {f}", .{
            self.radio_faults, self.heap_peak_bytes, self.heap_failures, self.fault_kinds,
        });
    }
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
        /// The `Application` backend over this node: valid once `init` succeeds.
        backend: esp_backend.Backend,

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
            options.radio.set_notify(.{ .context = &self.owner_state, .call = owner.Owner.WakeCallback.notify });
            errdefer {
                self.owner_state.radio.disable();
                options.radio.set_notify(null);
                owner.active.store(null, .release);
                self.store.deinit();
            }
            if (c.ezb_core_init() != c.EZB_ERR_NONE) return error.CoreInit;
            self.backend = .{
                .owner = &self.owner_state,
                .node = .{ .context = self, .process = process_erased, .next_deadline = next_deadline_erased },
            };
        }

        fn process_erased(context: *anyopaque) void {
            @as(*Self, @ptrCast(@alignCast(context))).process();
        }

        fn next_deadline_erased(context: *anyopaque) ?u64 {
            return @as(*const Self, @ptrCast(@alignCast(context))).next_deadline();
        }

        /// Call in the common foreground context. To stop an active core, call
        /// ezb_core_deinit first so it can retire its MAC operations.
        pub fn deinit(self: *Self) error{Busy}!void {
            if (owner.active.load(.acquire) != &self.owner_state or
                self.owner_state.processing or self.owner_state.radio.phase != .disabled) return error.Busy;
            c.ezb_core_deinit();
            self.owner_state.radio.disable();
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

        /// Foreground snapshot of the cumulative counts by reported radio fault reason.
        pub fn radio_fault_counts(self: *const Self) FaultCounts {
            return self.owner_state.radio.fault_counts;
        }

        pub fn status(self: *const Self) Status {
            return .{
                .radio_faults = self.radio_faults(),
                .heap_peak_bytes = self.heap_peak(),
                .heap_failures = self.heap_failures(),
                .fault_kinds = .{ .counts = self.radio_fault_counts() },
            };
        }

        /// Terminate an initialized node from the foreground, reporting pending radio faults first.
        pub fn panic(self: *Self, comptime format: []const u8, args: anytype) noreturn {
            self.owner_state.radio.panic(format, args);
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
