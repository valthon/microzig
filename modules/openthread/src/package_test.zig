const std = @import("std");
const drivers = @import("microzig").drivers;
const ot = @import("root.zig");
const settings = @import("settings.zig");
const c = ot.c;
const abi = ot.abi;
const Clock = drivers.base.ClockDevice;
const Radio = drivers.base.IEEE802154_Radio;
const Flash = drivers.kv_store.TestFlash(4, 4, 4096);
const settings_config: settings.Config = .{};
const sector_count = 5;
const FlashBytes = [sector_count * Flash.erase_size]u8;
const Store = drivers.kv_store.Store(*Flash, settings.Key, settings.store_options(*Flash, sector_count, settings_config));
const Node = ot.Node(.{ .Settings = Store, .settings_config = settings_config });

extern fn microzig_ot_read_stored_counter(instance: *c.otInstance, stored: *u32) bool;

test "form a network and reserve its frame counter on reboot" {
    var bytes: FlashBytes = @splat(0xff);
    var flash: Flash = .{ .mem = &bytes };
    var clock: Clock.TestDevice = .init();
    var radio: SilentRadio = .{ .clock = &clock };
    var node: Node = undefined;
    const args: Node.Init = .{
        .radio = .{ .ptr = &radio, .vtable = &SilentRadio.vtable },
        .clock = clock.clock_device(),
        .flash = &flash,
        .entropy = entropy,
        .eui64 = .{ 0x02, 0, 0, 0, 0, 0, 0, 1 },
        .fatal = fatal,
    };
    try node.init(args);
    try form_network(&node, &clock);
    try std.testing.expectError(error.Busy, node.deinit());
    var saved = try stored_counter(&node);
    try stop(&node);

    for (0..3) |_| {
        try node.init(args);
        const reserved = try stored_counter(&node);
        try std.testing.expectEqual(saved + Radio.unreported_counters, node.adapter.first_counter);
        try std.testing.expect(reserved > node.adapter.first_counter);
        saved = reserved;
        try stop(&node);
    }
}

test "the command line forms a network" {
    var bytes: FlashBytes = @splat(0xff);
    var flash: Flash = .{ .mem = &bytes };
    var clock: Clock.TestDevice = .init();
    var radio: SilentRadio = .{ .clock = &clock };
    var node: Node = undefined;
    try node.init(.{
        .radio = .{ .ptr = &radio, .vtable = &SilentRadio.vtable },
        .clock = clock.clock_device(),
        .flash = &flash,
        .entropy = entropy,
        .eui64 = .{ 0x02, 0, 0, 0, 0, 0, 0, 0xab },
        .fatal = fatal,
    });
    {
        const scope = node.enter();
        defer scope.leave();
        ot.cli.init(node.instance, Terminal.write);
        try Terminal.expect("eui64", "02000000000000ab\r\nDone\r\n");
        try Terminal.expect("dataset init new", "Done\r\n");
        try Terminal.expect("dataset networkname " ++ "nnnnnnnnnnnnnnnn", "Done\r\n");
        // The longest dataset in hex does not fit OpenThread's default line.
        try Terminal.expect("dataset set active " ++ zeros_hex, "Error 7: InvalidArgs\r\n");
        try Terminal.expect("dataset commit active", "Done\r\n");
        try Terminal.expect("ifconfig up", "Done\r\n");
        try Terminal.expect("thread start", "Done\r\n");
    }
    for (0..30_000) |_| {
        node.process();
        clock.elapse_time(1_000);
    }
    {
        const scope = node.enter();
        defer scope.leave();
        try Terminal.expect("state", "leader\r\nDone\r\n");
        try Terminal.expect("networkname", "nnnnnnnnnnnnnnnn" ++ "\r\nDone\r\n");
    }
    try stop(&node);
}

const zeros_hex: [508]u8 = @splat('0');

const Terminal = struct {
    var screen: [1024]u8 = undefined;
    var len: usize = 0;

    fn write(text: []const u8) void {
        @memcpy(screen[len..][0..text.len], text);
        len += text.len;
    }

    fn expect(comptime command: []const u8, comptime reply: []const u8) !void {
        var buffer: [command.len + 1]u8 = undefined;
        const line = try std.fmt.bufPrintSentinel(&buffer, "{s}", .{command}, 0);
        len = 0;
        ot.cli.input_line(line);
        try std.testing.expectEqualStrings(reply ++ "> ", screen[0..len]);
    }
};

test "instance routing keeps alarms and EUI-64s separate" {
    var first_bytes: FlashBytes = @splat(0xff);
    var second_bytes: FlashBytes = @splat(0xff);
    var first_flash: Flash = .{ .mem = &first_bytes };
    var second_flash: Flash = .{ .mem = &second_bytes };

    var first_clock: Clock.TestDevice = .{ .time = 0xfffffff0 };
    var second_clock: Clock.TestDevice = .{ .time = 500 };
    var first_radio: SilentRadio = .{ .clock = &first_clock };
    var second_radio: SilentRadio = .{ .clock = &second_clock };
    var first: Node = undefined;
    var second: Node = undefined;
    sar_draws = 0;
    try first.init(.{
        .radio = .{ .ptr = &first_radio, .vtable = &SilentRadio.vtable },
        .clock = first_clock.clock_device(),
        .flash = &first_flash,
        .entropy = sar_checked_entropy,
        .sar_entropy = switch_sar,
        .eui64 = .{ 0x02, 0, 0, 0, 0, 0, 0, 1 },
        .fatal = fatal,
    });
    defer stop(&first) catch @panic("failed to stop first test node");
    try second.init(.{
        .radio = .{ .ptr = &second_radio, .vtable = &SilentRadio.vtable },
        .clock = second_clock.clock_device(),
        .flash = &second_flash,
        .entropy = entropy,
        .eui64 = .{ 0x02, 0, 0, 0, 0, 0, 0, 2 },
        .aes = hardware_aes,
        .fatal = fatal,
    });
    defer stop(&second) catch @panic("failed to stop second test node");
    try std.testing.expect(first.instance != second.instance);
    try std.testing.expect(!sar_on);
    try std.testing.expect(sar_draws != 0);
    const calls = hardware_aes_calls;
    try check_aes(&first);
    try std.testing.expectEqual(calls, hardware_aes_calls);
    try check_aes(&second);
    try std.testing.expectEqual(calls + 1, hardware_aes_calls);
    fail_aes = true;
    defer fail_aes = false;
    try check_aes(&second);
    try std.testing.expectEqual(calls + 2, hardware_aes_calls);
    var eui64: [8]u8 = undefined;
    c.otPlatRadioGetIeeeEui64(second.instance, &eui64);
    try std.testing.expectEqual(2, eui64[7]);
    c.otPlatRadioGetIeeeEui64(first.instance, &eui64);
    try std.testing.expectEqual(1, eui64[7]);

    c.otPlatAlarmMicroStartAt(first.instance, 0xfffffff0, 32);
    c.otPlatAlarmMilliStartAt(second.instance, 0, 2);
    try std.testing.expectEqual(@as(?u64, 0x100000010), first.next_deadline());
    try std.testing.expectEqual(@as(?u64, 2000), second.next_deadline());
    first_clock.elapse_time(32);
    try std.testing.expect(first.wake());
    // A reference time ahead of now: fires at start + duration, not at once.
    c.otPlatAlarmMicroStartAt(first.instance, 0x10 + 100, 50);
    try std.testing.expectEqual(@as(?u64, 0x100000010 + 150), first.next_deadline());
    first_clock.elapse_time(149);
    try std.testing.expectEqual(@as(?u64, 0x100000010 + 150), first.next_deadline());
    first_clock.elapse_time(1);
    try std.testing.expectEqual(@as(?u64, 0x100000010 + 150), first.next_deadline());
    // The longest duration the contract allows, serviced one tick late,
    // is due rather than postponed.
    c.otPlatAlarmMicroStartAt(first.instance, 0x10 + 150, 0x7fffffff);
    try std.testing.expectEqual(@as(?u64, 0x100000010 + 150 + 0x7fffffff), first.next_deadline());
    first_clock.elapse_time(0x80000000);
    try std.testing.expectEqual(@as(?u64, 0x100000010 + 150 + 0x80000000), first.next_deadline());
    c.otPlatAlarmMicroStop(first.instance);
    c.otPlatAlarmMilliStop(second.instance);
}

fn form_network(node: *Node, clock: *Clock.TestDevice) !void {
    {
        const scope = node.enter();
        defer scope.leave();
        var dataset: abi.OperationalDataset = undefined;
        try expect_ok(abi.otDatasetCreateNewNetwork(node.instance, &dataset));
        try expect_ok(abi.otDatasetSetActive(node.instance, &dataset));
        try expect_ok(c.otIp6SetEnabled(node.instance, true));
        try expect_ok(c.otThreadSetEnabled(node.instance, true));
    }
    for (0..30_000) |_| {
        node.process();
        if (c.otThreadGetDeviceRole(node.instance) == c.OT_DEVICE_ROLE_LEADER) break;
        clock.elapse_time(1_000);
    }
    try std.testing.expectEqual(@as(c.otDeviceRole, c.OT_DEVICE_ROLE_LEADER), c.otThreadGetDeviceRole(node.instance));
}

fn expect_ok(result: c.otError) !void {
    try std.testing.expectEqual(@as(c.otError, c.OT_ERROR_NONE), result);
}

fn stop(node: *Node) !void {
    {
        const scope = node.enter();
        defer scope.leave();
        try expect_ok(c.otThreadSetEnabled(node.instance, false));
        try expect_ok(c.otIp6SetEnabled(node.instance, false));
        try expect_ok(c.otLinkSetEnabled(node.instance, false));
    }
    try node.deinit();
}

fn stored_counter(node: *Node) !u32 {
    const scope = node.enter();
    defer scope.leave();
    var stored: u32 = undefined;
    try std.testing.expect(microzig_ot_read_stored_counter(node.instance, &stored));
    return stored;
}

fn check_aes(node: *Node) !void {
    const scope = node.enter();
    defer scope.leave();
    var storage: [512]u8 align(8) = undefined;
    var context: c.otCryptoContext = .{ .mContext = &storage, .mContextSize = storage.len };
    const key: [16]u8 = @splat(0);
    const block: [16]u8 = @splat(0);
    var ciphertext: [16]u8 = undefined;
    try expect_ok(c.otPlatCryptoAesInit(&context));
    try expect_ok(c.otPlatCryptoAesSetKey(&context, &.{ .mKey = &key, .mKeyLength = key.len, .mKeyRef = 0 }));
    try expect_ok(c.otPlatCryptoAesEncrypt(&context, &block, &ciphertext));
    try expect_ok(c.otPlatCryptoAesFree(&context));
    try std.testing.expectEqual([16]u8{ 0x66, 0xe9, 0x4b, 0xd4, 0xef, 0x8a, 0x2c, 0x3b, 0x88, 0x4c, 0xfa, 0x59, 0xca, 0x34, 0x2b, 0x2e }, ciphertext);
}

var hardware_aes_calls: usize = 0;
var fail_aes = false;

fn hardware_aes(key: *const [16]u8, input: *const [16]u8, output: *[16]u8) error{Timeout}!void {
    hardware_aes_calls += 1;
    if (fail_aes) return error.Timeout;
    std.crypto.core.aes.Aes128.initEnc(key.*).encrypt(output, input);
}

var entropy_seed: u64 = 0;
var sar_on = false;
var sar_draws: usize = 0;

fn switch_sar(on: bool) bool {
    sar_on = on;
    return sar_on;
}

fn sar_checked_entropy(bytes: []u8) error{EntropyUnavailable}!void {
    if (!sar_on) return error.EntropyUnavailable;
    sar_draws += 1;
    return entropy(bytes);
}

fn entropy(bytes: []u8) error{EntropyUnavailable}!void {
    entropy_seed +%= 1;
    var random: std.Random.DefaultPrng = .init(entropy_seed);
    random.random().bytes(bytes);
}

fn fatal(cause: ot.FatalCause) noreturn {
    @panic(@tagName(cause));
}

const SilentRadio = struct {
    clock: *Clock.TestDevice,
    state: Radio.State = .disabled,
    notify: ?Radio.Notify = null,
    starts: bool = false,
    completion: ?Radio.TxStatus = null,
    ack_report: ?Radio.RxFrame = null,
    installed: ?Radio.MacKeys = null,
    next_counter: u32 = 0,
    installs: usize = 0,
    disable_calls: usize = 0,

    const vtable: Radio.VTable = .{
        .capabilities = capabilities,
        .now_us = now,
        .state = get_state,
        .receive_sensitivity = sensitivity,
        .enable = enable,
        .disable = disable,
        .sleep = sleep,
        .receive = receive,
        .receive_at = receive_at,
        .transmit = transmit,
        .rssi = rssi,
        .poll = poll,
        .fault_pending = fault_pending,
        .set_notify = set_notify,
        .set_pan_id = ignore_u16,
        .set_short_address = ignore_u16,
        .set_extended_address = ignore_extended,
        .set_pan_coordinator = ignore_bool,
        .set_accept_unaddressed = ignore_bool,
        .set_promiscuous = ignore_bool,
        .get_promiscuous = get_promiscuous,
        .set_rx_on_when_idle = set_idle,
        .set_tx_power = set_power,
        .get_tx_power = get_power,
        .set_cca_threshold = set_power,
        .get_cca_threshold = rssi,
        .set_src_match_enabled = ignore_bool,
        .add_src_match = source_match,
        .remove_src_match = source_match,
        .clear_src_match = clear_sources,
        .set_mac_keys = keys,
        .raise_frame_counter = raise,
        .set_csl = csl,
        .set_csl_sample_time = sample_time,
        .clock_accuracy = accuracy,
        .tx_at_lateness_us = lateness,
        .set_ack_probing = probing,
    };

    fn from(ptr: *anyopaque) *SilentRadio {
        return @ptrCast(@alignCast(ptr));
    }

    fn capabilities(_: *anyopaque) Radio.Capabilities {
        return .{
            .ack_timeout = true,
            .transmit_retries = true,
            .csma_backoff = true,
            .sleep_to_tx = true,
            .rx_on_when_idle = true,
            .src_match = true,
            .enhanced_ack = true,
            .transmit_security = true,
            .transmit_timing = true,
            .receive_timing = true,
            .receive_after_transmit = true,
        };
    }

    fn now(ptr: *anyopaque) u64 {
        return from(ptr).clock.time;
    }

    fn get_state(ptr: *anyopaque) Radio.State {
        return from(ptr).state;
    }

    fn sensitivity(_: *anyopaque) i8 {
        return -100;
    }

    fn enable(ptr: *anyopaque) Radio.Error!void {
        from(ptr).state = .sleep;
    }

    fn disable(ptr: *anyopaque) Radio.Error!void {
        const self = from(ptr);
        self.state = .disabled;
        self.disable_calls += 1;
    }

    fn sleep(ptr: *anyopaque) Radio.Error!void {
        from(ptr).state = .sleep;
    }

    fn receive(ptr: *anyopaque, _: u8) Radio.Error!void {
        from(ptr).state = .receive;
    }

    fn receive_at(_: *anyopaque, _: u8, _: u64, _: u32) Radio.Error!void {}

    fn transmit(ptr: *anyopaque, request: *const Radio.TxRequest) Radio.Error!void {
        const self = from(ptr);
        if (self.completion != null) return error.Busy;
        self.state = .transmit;
        self.starts = true;
        self.completion = if (request.bytes[0] & 0x20 != 0) .no_ack else .sent;
        if (self.notify) |notice| notice.call(notice.context);
    }

    fn poll(ptr: *anyopaque, _: Radio.PollMode) ?Radio.Event {
        const self = from(ptr);
        if (self.ack_report) |report| {
            self.ack_report = null;
            return .{ .rx = report };
        }
        if (self.starts) {
            self.starts = false;
            return .{ .tx_started = .{ .timestamp_us = self.clock.time, .attempt = 1 } };
        }
        const status = self.completion orelse return null;
        self.completion = null;
        self.state = .receive;
        return .{ .tx_done = .{ .status = status, .timestamp_us = self.clock.time } };
    }

    fn fault_pending(_: *anyopaque) Radio.FaultPending {
        return .{};
    }

    fn set_notify(ptr: *anyopaque, notify: ?Radio.Notify) void {
        from(ptr).notify = notify;
    }

    fn ignore_u16(_: *anyopaque, _: u16) void {}
    fn ignore_extended(_: *anyopaque, _: [8]u8) void {}
    fn ignore_bool(_: *anyopaque, _: bool) void {}
    fn get_promiscuous(_: *anyopaque) bool {
        return false;
    }
    fn set_idle(_: *anyopaque, _: bool) Radio.Error!void {}
    fn set_power(_: *anyopaque, _: i8) Radio.Error!void {}
    fn get_power(_: *anyopaque) i8 {
        return 0;
    }
    fn rssi(_: *anyopaque) Radio.Error!i8 {
        return -100;
    }
    fn source_match(_: *anyopaque, _: Radio.Address) Radio.Error!void {}
    fn clear_sources(_: *anyopaque, _: Radio.AddressKind) void {}
    fn keys(ptr: *anyopaque, set: *const Radio.MacKeys) Radio.Error!void {
        const self = from(ptr);
        const retained = if (self.installed) |old| std.mem.eql(u8, &old.current, &set.current) else false;
        if (!retained) self.next_counter = set.frame_counter;
        self.installed = set.*;
        self.installs += 1;
    }
    fn raise(ptr: *anyopaque, counter: u32) void {
        const self = from(ptr);
        self.next_counter = @max(self.next_counter, counter);
    }
    fn take_counter(self: *SilentRadio) u32 {
        defer self.next_counter += 1;
        return self.next_counter;
    }
    fn csl(_: *anyopaque, _: ?Radio.Csl) Radio.Error!void {}
    fn sample_time(_: *anyopaque, _: u64) void {}
    fn accuracy(_: *anyopaque) Radio.ClockAccuracy {
        return .{ .ppm = 20, .uncertainty_10us = 1 };
    }
    fn lateness(_: *anyopaque) u16 {
        return 0;
    }
    fn probing(_: *anyopaque, _: Radio.Peer, _: Radio.LinkMetrics) Radio.Error!void {}
};

extern fn microzig_test_catch_fatal(run: *const fn (*anyopaque) callconv(.c) void, context: *anyopaque) c_int;
extern fn microzig_test_fatal(cause: c_int) noreturn;
extern fn microzig_test_child(run: *const fn (*anyopaque) callconv(.c) void, context: *anyopaque) c_int;

fn catchable_fatal(cause: ot.FatalCause) noreturn {
    microzig_test_fatal(fatal_code(cause));
}

fn fatal_code(cause: ot.FatalCause) c_int {
    return @as(c_int, @backingInt(cause)) + 1;
}

const Fixture = struct {
    clock: Clock.TestDevice = .init(),
    radio: SilentRadio = undefined,
    node: Node = undefined,
    flash: Flash,

    fn init(self: *Fixture, hook: *const fn (ot.FatalCause) noreturn) !void {
        self.radio = .{ .clock = &self.clock };
        try self.node.init(self.args(hook));
    }

    /// The radio secured an ACK with this counter of its current key, and perhaps withheld it.
    fn report_ack(self: *Fixture, counter: u32, sent: bool) void {
        self.radio.ack_report = .{
            .bytes = &.{ 1, 0, 0 },
            .fcs = .{ 0, 0 },
            .channel = 11,
            .rssi = -30,
            .lqi = 100,
            .timestamp_us = self.clock.time,
            .ack_sent = sent,
            .ack_security = .{ .frame_counter = counter, .key_index = self.radio.installed.?.index },
        };
    }

    fn args(self: *Fixture, hook: *const fn (ot.FatalCause) noreturn) Node.Init {
        return .{
            .radio = .{ .ptr = &self.radio, .vtable = &SilentRadio.vtable },
            .clock = self.clock.clock_device(),
            .flash = &self.flash,
            .entropy = entropy,
            .eui64 = .{ 0x02, 0, 0, 0, 0, 0, 0, 1 },
            .fatal = hook,
        };
    }
};

const FailedOperation = enum { counter, key_change, entropy };
const Crash = struct {
    bytes: FlashBytes,
    operation: FailedOperation,
    old_keys: Radio.MacKeys = undefined,
    spent: u32 = undefined,
    sequence: u32 = undefined,

    fn run(raw: *anyopaque) callconv(.c) void {
        const self: *Crash = @ptrCast(@alignCast(raw));
        self.check_fatal() catch |err| {
            std.debug.print("fatal path check failed: {t}\n", .{err});
            std.c._exit(1);
        };
    }

    fn check_fatal(self: *Crash) !void {
        var fixture: Fixture = .{ .flash = .{ .mem = &self.bytes } };
        try fixture.init(catchable_fatal);
        const node = &fixture.node;
        const scope = node.enter();
        defer scope.leave();
        try expect_ok(c.otLinkSetEnabled(node.instance, true));
        try std.testing.expect(fixture.radio.state != .disabled);
        self.old_keys = fixture.radio.installed.?;
        self.sequence = c.otThreadGetKeySequenceCounter(node.instance);
        const installs = fixture.radio.installs;
        const disables = fixture.radio.disable_calls;
        const reserved = try stored_counter(node);
        try std.testing.expect(reserved > fixture.radio.next_counter);
        // Model the last ACK before the next reservation is due.
        fixture.radio.next_counter = reserved - 1;
        self.spent = fixture.radio.take_counter();

        var expected_cause: ot.FatalCause = .store;
        switch (self.operation) {
            .counter => {
                fixture.report_ack(self.spent, true);
            },
            .key_change => {
                c.otThreadSetKeySequenceCounter(node.instance, self.sequence + 1);
                const held = node.adapter.held.?;
                try std.testing.expect(!std.mem.eql(u8, &self.old_keys.current, &held.keys.?.current));
                try std.testing.expectEqual(installs, fixture.radio.installs);
            },
            .entropy => {
                expected_cause = .entropy;
                node.owner.entropy = unavailable_entropy;
            },
        }

        if (expected_cause == .store) fixture.flash.arm(0, .{ .cut = .none }, 0);
        const run_operation = struct {
            fn call(raw: *anyopaque) callconv(.c) void {
                const input: *Node = @ptrCast(@alignCast(raw));
                input.process();
            }
            fn entropy_call(_: *anyopaque) callconv(.c) void {
                var byte: u8 = undefined;
                if (c.otPlatEntropyGet(&byte, 1) != c.OT_ERROR_NONE) std.c._exit(2);
            }
        };
        const operation = if (self.operation == .entropy) &run_operation.entropy_call else &run_operation.call;
        try std.testing.expectEqual(fatal_code(expected_cause), microzig_test_catch_fatal(operation, node));
        try std.testing.expectEqual(disables + 1, fixture.radio.disable_calls);
        try std.testing.expectEqual(Radio.State.disabled, fixture.radio.state);
        try std.testing.expectEqual(installs, fixture.radio.installs);
        try std.testing.expectEqual(self.old_keys, fixture.radio.installed.?);
        try std.testing.expectEqual(expected_cause == .store, fixture.flash.triggered);
        try std.testing.expect(!fixture.flash.tripped_erase);
    }
};

fn unavailable_entropy(_: []u8) error{EntropyUnavailable}!void {
    return error.EntropyUnavailable;
}

fn check_reboot(operation: FailedOperation) !void {
    const memory = std.c.mmap(null, @sizeOf(Crash), .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED, .ANONYMOUS = true }, -1, 0);
    if (memory == std.c.MAP_FAILED) return error.MapFailed;
    defer std.testing.expectEqual(0, std.c.munmap(@alignCast(memory), @sizeOf(Crash))) catch @panic("munmap failed");
    const crash: *Crash = @ptrCast(@alignCast(memory));
    crash.* = .{ .bytes = @splat(0xff), .operation = operation };

    var fixture: Fixture = .{ .flash = .{ .mem = &crash.bytes } };
    try fixture.init(fatal);
    try form_network(&fixture.node, &fixture.clock);
    try stop(&fixture.node);

    try std.testing.expectEqual(0, microzig_test_child(Crash.run, crash));
    try fixture.init(fatal);
    defer stop(&fixture.node) catch @panic("failed to stop restored node");
    try std.testing.expectEqual(crash.sequence, c.otThreadGetKeySequenceCounter(fixture.node.instance));
    try std.testing.expectEqual(crash.old_keys.current, fixture.radio.installed.?.current);
    const first_usable = fixture.radio.take_counter();
    try std.testing.expect(first_usable > crash.old_keys.frame_counter);
    try std.testing.expect(first_usable > crash.spent);
    try std.testing.expect((try stored_counter(&fixture.node)) > first_usable);
}

test "frame counter write failure disables the radio and reboot advances its counter" {
    try check_reboot(.counter);
}

test "key change write failure disables the radio without installing the new keys" {
    try check_reboot(.key_change);
}

test "entropy failure disables the radio and calls fatal" {
    try check_reboot(.entropy);
}

test "failed init releases the settings and owner and registers no notification" {
    var bytes: FlashBytes = @splat(0xff);
    var fixture: Fixture = .{ .flash = .{ .mem = &bytes } };
    fixture.radio = .{ .clock = &fixture.clock };
    var args = fixture.args(fatal);
    fixture.flash.arm(0, .backend, 0);
    try std.testing.expectError(error.Injected, fixture.node.init(args));
    try std.testing.expect(!fixture.node.settings.open);
    try std.testing.expect(fixture.radio.notify == null);
    fixture.flash.disarm();

    var without_filter = SilentRadio.vtable;
    without_filter.set_accept_unaddressed = null;
    args.radio.vtable = &without_filter;
    try std.testing.expectError(error.Unsupported, fixture.node.init(args));
    try std.testing.expect(!fixture.node.settings.open);
    try std.testing.expect(fixture.radio.notify == null);

    try fixture.init(fatal);
    try stop(&fixture.node);
    try std.testing.expect(fixture.radio.notify == null);
}

test "the radio passes a counter that an old key reports late" {
    var bytes: FlashBytes = @splat(0xff);
    var fixture: Fixture = .{ .flash = .{ .mem = &bytes } };
    try fixture.init(fatal);
    try form_network(&fixture.node, &fixture.clock);
    defer stop(&fixture.node) catch @panic("failed to stop node");
    // A new network key keeps the key index, so OpenThread takes this for the current key's.
    const late = fixture.radio.next_counter + 100;
    fixture.report_ack(late, true);
    try std.testing.expect(fixture.node.wake());
    fixture.node.process();
    try std.testing.expectEqual(late + 1, fixture.radio.next_counter);
}

test "a withheld ACK has spent its counter" {
    var bytes: FlashBytes = @splat(0xff);
    var fixture: Fixture = .{ .flash = .{ .mem = &bytes } };
    try fixture.init(fatal);
    try form_network(&fixture.node, &fixture.clock);
    defer stop(&fixture.node) catch @panic("failed to stop node");
    const spent = fixture.radio.next_counter + 100;
    fixture.report_ack(spent, false);
    fixture.node.process();
    try std.testing.expectEqual(spent + 1, fixture.radio.next_counter);
}

extern fn microzig_test_store_counters(instance: *c.otInstance, mac: u32, mle: u32) c.otError;
extern fn microzig_test_stored_mle_counter(instance: *c.otInstance, stored: *u32) bool;
extern fn microzig_test_use_mle_counter(instance: *c.otInstance) void;

const store_ahead = 1000;

const Exhaustion = struct {
    const Counter = enum { mac, mle };

    bytes: FlashBytes,
    counter: Counter,
    running: bool,
    fits: bool,

    /// A flash image of a node that formed a network and then used up most of its counters.
    fn prepare(self: *Exhaustion, restored: u32) !void {
        var fixture: Fixture = .{ .flash = .{ .mem = &self.bytes } };
        try fixture.init(fatal);
        try form_network(&fixture.node, &fixture.clock);
        try stop(&fixture.node);
        try fixture.init(fatal);
        {
            const scope = fixture.node.enter();
            defer scope.leave();
            const mac = if (self.counter == .mac) restored else store_ahead;
            const mle = if (self.counter == .mle) restored else store_ahead;
            try expect_ok(microzig_test_store_counters(fixture.node.instance, mac, mle));
        }
        try stop(&fixture.node);
    }

    /// Runs in a child process, because fatal abandons the node.
    fn run(raw: *anyopaque) callconv(.c) void {
        const self: *Exhaustion = @ptrCast(@alignCast(raw));
        self.check() catch |err| {
            std.debug.print("exhausted counter check failed: {t}\n", .{err});
            std.c._exit(1);
        };
    }

    fn check(self: *Exhaustion) !void {
        var fixture: Fixture = .{ .flash = .{ .mem = &self.bytes } };
        const call = struct {
            fn boot(raw: *anyopaque) callconv(.c) void {
                const input: *Fixture = @ptrCast(@alignCast(raw));
                input.init(catchable_fatal) catch std.c._exit(2);
            }
            fn process(raw: *anyopaque) callconv(.c) void {
                const input: *Fixture = @ptrCast(@alignCast(raw));
                input.node.process();
            }
            fn send_mle(raw: *anyopaque) callconv(.c) void {
                const input: *Fixture = @ptrCast(@alignCast(raw));
                const scope = input.node.enter();
                defer scope.leave();
                for (0..store_ahead) |_| microzig_test_use_mle_counter(input.node.instance);
            }
        };
        var step = &call.boot;
        if (self.running) {
            try fixture.init(catchable_fatal);
            switch (self.counter) {
                .mac => {
                    const scope = fixture.node.enter();
                    defer scope.leave();
                    try expect_ok(c.otLinkSetEnabled(fixture.node.instance, true));
                    // The ACK takes the last counter reserved, so OpenThread reserves more.
                    fixture.report_ack(try stored_counter(&fixture.node) - 1, true);
                    step = &call.process;
                },
                .mle => step = &call.send_mle,
            }
        }
        const before = self.bytes;
        const result = microzig_test_catch_fatal(step, &fixture);
        if (self.fits) {
            try std.testing.expectEqual(0, result);
            const scope = fixture.node.enter();
            defer scope.leave();
            var stored: u32 = undefined;
            try std.testing.expect(switch (self.counter) {
                .mac => microzig_ot_read_stored_counter(fixture.node.instance, &stored),
                .mle => microzig_test_stored_mle_counter(fixture.node.instance, &stored),
            });
            try std.testing.expectEqual(std.math.maxInt(u32), stored);
        } else {
            try std.testing.expectEqual(fatal_code(.counters_exhausted), result);
            try std.testing.expectEqual(Radio.State.disabled, fixture.radio.state);
            try std.testing.expectEqualSlices(u8, &before, &self.bytes);
        }
    }
};

test "a counter reservation that would wrap is fatal" {
    const last = std.math.maxInt(u32) - store_ahead;
    for ([_]Exhaustion.Counter{ .mac, .mle }) |counter| {
        for ([_]bool{ false, true }) |running| {
            for ([_]bool{ true, false }) |fits| {
                var trial: Exhaustion = .{ .bytes = @splat(0xff), .counter = counter, .running = running, .fits = fits };
                const reserve_at: u32 = if (fits) last else last + 1;
                // Booting reserves once, up to the counter at which a running node must reserve again.
                try trial.prepare(if (running) reserve_at - store_ahead else reserve_at);
                std.testing.expectEqual(0, microzig_test_child(Exhaustion.run, &trial)) catch |err| {
                    std.debug.print("{t} counter, running {}, fits {}\n", .{ counter, running, fits });
                    return err;
                };
            }
        }
    }
}
