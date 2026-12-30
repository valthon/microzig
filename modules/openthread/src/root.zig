//! Thread over OpenThread. See docs/design/openthread.md.

const drivers = @import("microzig").drivers;
const options = @import("openthread_options");
const routing = @import("owner.zig");
const alarm = @import("alarm.zig");
const Adapter = @import("radio.zig").Adapter;

pub const Crypto = @import("crypto_hooks.zig").Crypto;

pub const c = @import("c");
pub const border_router_enabled = options.border_router;
pub const border_router_services = options.border_router_services;
pub const multicast_forwarding = options.multicast_forwarding;
pub const nat64 = options.nat64;
pub const prefix_delegation = options.prefix_delegation;

pub fn current_border_router_context() ?*anyopaque {
    return routing.current().border_router;
}

/// Context for the border router's instance-aware platform callbacks.
pub fn border_router_context(instance: *c.otInstance) *?*anyopaque {
    if (!border_router_enabled) @compileError("build OpenThread with border_router enabled");
    return &routing.from(instance).border_router;
}

pub const abi = @import("abi.zig");
pub const settings = @import("settings.zig");
/// OpenThread's command line, with the package's `cli` option.
pub const cli = if (options.cli) @import("cli.zig") else @compileError("build the openthread package with .cli = true");
pub const Rcp = if (routing.is_rcp) @import("rcp.zig").Rcp else @compileError("build the openthread package with .role = .rcp");
pub const FatalCause = @import("radio.zig").FatalCause;

comptime {
    _ = alarm;
    _ = abi;
    if (routing.is_rcp) {
        _ = Rcp;
    } else {
        _ = @import("platform.zig");
    }
    _ = @import("crypto.zig");
    _ = @import("crypto_hooks.zig");
    _ = @import("radio.zig");
}

pub fn Node(comptime config: struct { Settings: type, settings_config: settings.Config = .{} }) type {
    if (routing.is_rcp) @compileError("Node requires the ftd or mtd role");
    if (options.role == .ftd and config.settings_config.max_children < options.max_children)
        @compileError("the settings must have a slot for each child");
    return struct {
        const Self = @This();
        const Settings = settings.SettingsWithConfig(config.Settings, config.settings_config);

        instance: *c.otInstance,
        owner: routing.Owner,
        adapter: Adapter,
        settings: Settings,
        processing: bool,

        pub const Init = struct {
            radio: drivers.base.IEEE802154_Radio,
            clock: drivers.base.ClockDevice,
            flash: @FieldType(config.Settings, "flash"),
            entropy: routing.Entropy,
            eui64: [8]u8,
            aes: ?routing.Aes = null,
            sar_entropy: ?routing.SarEntropy = null,
            fatal: *const fn (FatalCause) noreturn,
        };

        /// The node and its flash backend must remain at fixed addresses until deinit.
        /// The application serializes all calls to OpenThread in one foreground context.
        pub fn init(self: *Self, args: Init) !void {
            const slot = try routing.claim(&self.owner);
            self.settings = .{};
            errdefer self.settings.deinit();
            try self.settings.init(args.flash);
            try self.adapter.init(args.radio, args.fatal);
            errdefer self.adapter.deinit() catch unreachable;
            self.adapter.eui64 = args.eui64;
            self.processing = false;
            self.owner = .{
                .slot = @intCast(slot),
                .radio = &self.adapter,
                .clock = args.clock,
                .entropy = args.entropy,
                .aes = args.aes,
                .settings = .{
                    .ptr = &self.settings,
                    .get = get_setting,
                    .set = set_setting,
                    .add = add_setting,
                    .delete = delete_setting,
                    .wipe = wipe_settings,
                },
            };
            routing.attach(&self.owner);
            errdefer routing.detach(&self.owner);
            const scope = self.enter();
            defer scope.leave();
            self.instance = instance: {
                if (args.sar_entropy) |switch_source| _ = switch_source(true);
                defer if (args.sar_entropy) |switch_source| {
                    _ = switch_source(false);
                };
                break :instance (if (options.multiple_instances)
                    c.otInstanceInitMultiple(@intCast(slot))
                else
                    c.otInstanceInitSingle()) orelse return error.InstanceInitializationFailed;
            };
            self.owner.instance = self.instance;
            // The radio starts past the restored counter, so reserve past that before any traffic.
            routing.store(self.instance);
            self.adapter.initialized = true;
        }

        /// Disable Thread, IPv6 and the link in the C API before teardown.
        pub fn deinit(self: *Self) error{Busy}!void {
            if (self.processing) return error.Busy;
            const scope = self.enter();
            defer scope.leave();
            if (c.otPlatRadioGetState(self.instance) != c.OT_RADIO_STATE_DISABLED) return error.Busy;
            c.otInstanceFinalize(self.instance);
            try self.adapter.deinit();
            self.settings.deinit();
            routing.detach(&self.owner);
        }

        /// Surround direct C API calls with a scope when multiple instances are enabled.
        pub fn enter(self: *Self) routing.Scope {
            return routing.enter(&self.owner);
        }

        pub fn process(self: *Self) void {
            if (self.processing) @panic("Node.process called from an OpenThread callback");
            self.processing = true;
            defer self.processing = false;
            const scope = self.enter();
            defer scope.leave();
            self.owner.pending.store(false, .release);
            self.adapter.process(self.instance);
            alarm.process(&self.owner, self.instance);
            c.otTaskletsProcess(self.instance);
        }

        /// True when foreground work is ready. The application must pair this
        /// with its platform's interrupt-safe sleep entry.
        pub fn wake(self: *Self) bool {
            if (self.adapter.wake.load(.acquire)) return true;
            if (self.owner.pending.load(.acquire) or c.otTaskletsArePending(self.instance)) return true;
            const deadline = self.next_deadline() orelse return false;
            return deadline <= self.owner.now_us();
        }

        /// Next deadline on the ClockDevice clock, in microseconds.
        pub fn next_deadline(self: *const Self) ?u64 {
            const now = self.owner.now_us();
            const timer = alarm.next_deadline(&self.owner, now);
            if (self.adapter.next_deadline_us()) |deadline| {
                const radio_now = self.adapter.radio.now_us();
                const converted = now +| (deadline -| radio_now);
                return @min(timer orelse converted, converted);
            }
            return timer;
        }

        fn get_setting(ptr: *anyopaque, key: u16, index: c_int, dst: ?[]u8, length: ?*u16) !void {
            const backend: *Settings = @ptrCast(@alignCast(ptr));
            return backend.get(key, index, dst, length);
        }

        fn set_setting(ptr: *anyopaque, key: u16, value: []const u8) !void {
            const backend: *Settings = @ptrCast(@alignCast(ptr));
            try backend.set(key, value);
        }

        fn add_setting(ptr: *anyopaque, key: u16, value: []const u8) !void {
            const backend: *Settings = @ptrCast(@alignCast(ptr));
            try backend.add(key, value);
        }

        fn delete_setting(ptr: *anyopaque, key: u16, index: c_int) !void {
            const backend: *Settings = @ptrCast(@alignCast(ptr));
            try backend.delete(key, index);
        }

        fn wipe_settings(ptr: *anyopaque) !void {
            const backend: *Settings = @ptrCast(@alignCast(ptr));
            try backend.wipe();
        }
    };
}
