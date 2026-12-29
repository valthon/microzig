//! Tests of usb.zig on the model of the controller, with core's own controller and CDC class behind it.
const std = @import("std");
const microzig = @import("microzig");
const driver = @import("usb.zig");
const model_file = @import("usb_model.zig");
const Model = model_file.Model;
const Variant = model_file.Variant;
const Host = model_file.Host;
const Request = Host.Request;
const usb = microzig.core.usb;
const CDC = usb.drivers.CDC;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualSlices = std.testing.expectEqualSlices;

const Dispatch = @FieldType(driver.Config, "dispatch");
const dispatches = [_]Dispatch{ .foreground, .interrupt };

// Requests

fn setup_bytes(request_type: u8, request: u8, value: u16, index: u16, length: u16) [8]u8 {
    var bytes: [8]u8 = .{ request_type, request, 0, 0, 0, 0, 0, 0 };
    std.mem.writeInt(u16, bytes[2..4], value, .little);
    std.mem.writeInt(u16, bytes[4..6], index, .little);
    std.mem.writeInt(u16, bytes[6..8], length, .little);
    return bytes;
}

fn get_descriptor(kind: u8, index: u8, length: u16) Request {
    return .{ .setup = setup_bytes(0x80, 6, @as(u16, kind) << 8 | index, 0, length) };
}

fn set_address(address: u7) Request {
    return .{ .setup = setup_bytes(0, 5, address, 0, 0) };
}

fn set_configuration(value: u8) Request {
    return .{ .setup = setup_bytes(0, 9, value, 0, 0) };
}

const coding_115200 = [7]u8{ 0x00, 0xc2, 0x01, 0, 0, 0, 8 };
const coding_1200 = [7]u8{ 0xb0, 0x04, 0, 0, 0, 0, 8 };

fn set_line_coding(coding: []const u8) Request {
    return .{ .setup = setup_bytes(0x21, 0x20, 0, 0, @intCast(coding.len)), .data = coding };
}

const get_line_coding: Request = .{ .setup = setup_bytes(0xa1, 0x21, 0, 0, 7) };

fn set_dtr(high: bool) Request {
    return .{ .setup = setup_bytes(0x21, 0x22, @intFromBool(high), 0, 0) };
}

fn set_halt(endpoint: u8, set: bool) Request {
    return .{ .setup = setup_bytes(2, if (set) 3 else 1, 0, endpoint, 0) };
}

const allow_wakeup: Request = .{ .setup = setup_bytes(0, 3, 1, 0, 0) };
/// Of a vendor, and in no class.
const unsupported: Request = .{ .setup = setup_bytes(0xc0, 0x55, 0, 0, 4) };
const unsupported_write: Request = .{ .setup = setup_bytes(0x40, 0x55, 0, 0, 4), .data = "1234" };

var suspends: usize = 0;
var resumes: usize = 0;

fn count_suspend() void {
    suspends += 1;
}

fn count_resume() void {
    resumes += 1;
}

/// A device with an echo, on the model.
fn Fixture(comptime dispatch: Dispatch) type {
    return struct {
        const Self = @This();
        const Device = driver.Device(Model, .{ .max_endpoint = 2, .dispatch = dispatch, .times_arms = true });
        const Controller = usb.DeviceController(.{
            .device_triple = .unspecified,
            .bcd_device = .v1_00,
            .serial = "1234",
            .device_capabilities = Device.device_capabilities,
            .on_suspend = count_suspend,
            .on_resume = count_resume,
        }, &.{usb.Configuration(
            .{
                .attributes = .{ .self_powered = false, .can_remote_wakeup = true },
                .max_current_ma = 50,
                .unique_endpoints = false,
            },
            .{ .serial = CDC{} },
        )});

        device: Device = .{},
        controller: Controller = .init,
        app: enum { echo, stream, idle } = .echo,
        generation: ?u64 = null,
        buffer: [64]u8 = undefined,
        len: usize = 0,
        at: usize = 0,
        counter: u8 = 0,
        passes: usize = 0,

        fn init(f: *Self) !void {
            // Core warns about each request that it refuses.
            std.testing.log_level = .err;
            f.* = .{};
            try f.device.init();
            try f.check();
        }

        fn io(f: *Self) *Model {
            return &f.device.io;
        }

        fn serial(f: *Self) ?*CDC.Runtime {
            return if (f.controller.drivers()) |drivers| &drivers.serial else null;
        }

        fn check(f: *Self) !void {
            const model = f.io();
            model.check_guards();
            if (model.failure) |rule| {
                std.debug.print("at access {}: {s}\n", .{ model.accesses, rule });
                return error.RuleBroken;
            }
            if (model.masked_at != null) return error.LeftMasked;
            if (model.holds != @intFromBool(f.device.phase == .live)) return error.WrongHold;
        }

        fn pass(f: *Self) !void {
            const model = f.io();
            const before = model.events_raised;
            model.line_pending = false;
            f.device.poll(&f.controller);
            f.passes += 1;
            try f.check();
            if (model.interrupt_asserted() and model.events_raised == before) return error.InterruptStorm;
        }

        fn work(f: *Self) !void {
            const runtime = f.serial() orelse {
                f.generation = null;
                return;
            };
            const session = runtime.session();
            const generation = @as(u64, f.controller.get_configuration_generation()) << 32 | session.generation;
            if (f.generation != generation) {
                f.generation = generation;
                f.len = 0;
                f.at = 0;
                f.counter = 0;
            }
            switch (f.app) {
                .idle => return,
                .echo => {
                    if (f.at == f.len) {
                        f.len = runtime.read(&f.buffer);
                        f.at = 0;
                    }
                    f.at += runtime.write(f.buffer[f.at..f.len]);
                    if (f.at == f.len) _ = runtime.flush();
                },
                .stream => if (session.phase == .open) {
                    _ = runtime.read(&f.buffer);
                    const n = runtime.write(&.{f.counter});
                    f.counter +%= @intCast(n);
                },
            }
            try f.check();
        }

        fn step(f: *Self, idle_us: u32) !void {
            const model = f.io();
            if (dispatch == .foreground or model.line_enabled and (model.line_pending or model.interrupt_asserted()))
                try f.pass();
            try f.work();
            if (!model.interrupt_asserted()) model.advance(@as(u64, idle_us) * 1000);
        }

        fn run(f: *Self, time_us: u32, idle_us: u32) !void {
            const end = f.io().now + @as(u64, time_us) * 1000;
            while (f.io().now < end) try f.step(idle_us);
        }

        fn finish(f: *Self) !*Host.Transfer {
            const host = &f.io().host;
            const end = f.io().now + 200_000_000;
            while (f.io().now < end) {
                if (host.replacement == null) if (host.control) |*transfer| switch (transfer.stage) {
                    .done, .stalled, .lost => {
                        // The device sees the end of the status stage.
                        try f.step(5);
                        try f.step(5);
                        return transfer;
                    },
                    else => {},
                };
                try f.step(5);
            }
            return error.NoAnswer;
        }

        fn request(f: *Self, transfer: Request) !*Host.Transfer {
            f.io().host.request(transfer);
            return f.finish();
        }

        fn expect_done(f: *Self, transfer: Request) !void {
            try expectEqual(.done, (try f.request(transfer)).stage);
        }

        fn expect_stalled(f: *Self, transfer: Request) !void {
            try expectEqual(.stalled, (try f.request(transfer)).stage);
        }

        fn reset(f: *Self) !void {
            f.io().host.wants_reset = true;
            f.io().host.next_at = f.io().now;
            const count = f.io().host.bus_resets;
            while (f.io().host.bus_resets == count) try f.step(20);
            try f.run(10_000, 200);
        }

        /// From a bus reset to an open terminal.
        fn configure(f: *Self) !void {
            try f.expect_done(set_address(5));
            try expectEqual(5, f.io().address);
            try f.open();
            // No packet of before the reset is left in a bank.
            try f.run(200, 5);
            try expectEqual(0, f.io().host.received_len);
        }

        fn open(f: *Self) !void {
            try f.expect_done(set_configuration(1));
            try f.expect_done(set_line_coding(&coding_115200));
            try f.expect_done(set_dtr(true));
            f.io().host.reads = true;
        }

        /// Until the next SETUP waits for a pass.
        fn wait_for_setup(f: *Self) void {
            while (!f.io().endpoint_events[0].setup) f.io().advance(1000);
        }

        /// Whether the CPU has all of EP0's banks.
        fn is_control_closed(f: *Self) bool {
            const status = f.io().status[0];
            return status.out_full and !status.in_ready and !status.stall_in and !status.stall_out;
        }

        fn enumerate(f: *Self) !void {
            try f.reset();
            try f.configure();
        }

        fn expect_echo(f: *Self, data: []const u8) !void {
            const host = &f.io().host;
            host.received_len = 0;
            host.out = data;
            const end = f.io().now + 200_000_000;
            while (f.io().now < end and host.received_len < data.len) try f.step(5);
            try expectEqualSlices(u8, data, host.received[0..host.received_len]);
            try f.run(300, 5);
            try expectEqual(data.len, host.received_len);
        }
    };
}

const pattern: [512]u8 = pattern: {
    @setEvalBranchQuota(2000);
    var bytes: [512]u8 = undefined;
    for (&bytes, 0..) |*byte, i| byte.* = @truncate(i * 7 + i / 256);
    break :pattern bytes;
};

/// Runs `first` once for each access that it takes, each time with `action` before that access. `after` then
/// has to find the device in order. The fixture must not move, since it points into itself.
fn sweep(f: anytype, first: Request, action: *const fn (*Model) void, context: anytype) !void {
    const Snapshot = struct {
        var bytes: @TypeOf(f.*) = undefined;
    };
    Snapshot.bytes = f.*;
    const start = f.io().accesses;
    _ = try f.request(first);
    try f.run(100, 5);
    const count = f.io().accesses - start;
    for (1..count) |k| {
        f.* = Snapshot.bytes;
        f.io().host.request(first);
        f.io().action = .{ .at = start + k, .function = action };
        errdefer std.debug.print("injected at access {} of {} in {any}\n", .{ k, count, first.setup });
        while (f.io().action != null) try f.step(5);
        try context.after(f);
    }
    f.* = Snapshot.bytes;
}

var injected: Request = undefined;

fn inject_setup(model: *Model) void {
    model.host.request(injected);
    model.host.next_at = @min(model.host.next_at, model.now);
}

fn inject_reset(model: *Model) void {
    model.host.reset_bus(model);
}

// Attaching

test "the pull-up goes on after everything is set up, and 2 ms after the last detach" {
    inline for (dispatches) |dispatch| {
        const S = struct {
            var f: Fixture(dispatch) = undefined;
        };
        const f = &S.f;
        // The model has rules for the order.
        try f.init();
        try expect(f.io().is_attached());
        try expectEqual(1, f.io().attachments);
        try expect(f.io().endpoint_enables[0].setup and f.io().enables.reset);
        try expectEqual(dispatch == .interrupt, f.io().line_enabled);
    }
}

test "a controller that does not start gives an error, and init can be called again" {
    const Case = struct { @FieldType(Model, "fault"), anyerror };
    for ([_]Case{ .{ .no_clock, error.ChannelInUse }, .{ .reset_hangs, error.Timeout }, .{ .enable_hangs, error.Timeout } }) |case| {
        const S = struct {
            var f: Fixture(.interrupt) = undefined;
        };
        const f = &S.f;
        f.* = .{};
        f.io().fault = case[0];
        try std.testing.expectError(case[1], f.device.init());
        try expect(!f.io().is_attached() and !f.io().line_enabled);
        try expectEqual(0, f.io().holds);
        const accesses = f.io().accesses;
        try f.pass();
        try expectEqual(accesses, f.io().accesses);

        f.io().fault = .none;
        try f.device.init();
        try f.enumerate();
        try f.expect_echo("again");
    }
}

test "the interrupt handler is one pass" {
    const S = struct {
        var f: Fixture(.interrupt) = undefined;
        const handler = Fixture(.interrupt).Device.interrupt(&f.device, &f.controller);
    };
    try S.f.init();
    S.f.io().bus_reset();
    S.handler();
    try expect(!S.f.io().events.reset);
}

// Enumeration and data

test "a host enumerates the device as Windows does, and gets every length back" {
    inline for (dispatches) |dispatch| {
        const S = struct {
            var f: Fixture(dispatch) = undefined;
        };
        const f = &S.f;
        try f.init();
        try f.reset();
        const first = try f.request(get_descriptor(1, 0, 64));
        try expectEqual(.done, first.stage);
        try expectEqual(18, first.len);
        try f.reset();
        try f.expect_done(set_address(5));
        try f.expect_done(get_descriptor(1, 0, 18));
        const configuration = try f.request(get_descriptor(2, 0, 255));
        try expectEqual(.done, configuration.stage);
        try expectEqual(configuration.len, std.mem.readInt(u16, configuration.buffer[2..4], .little));
        try expect(configuration.len > 64);
        for (0..4) |i| try f.expect_done(get_descriptor(3, @intCast(i), 255));
        // No such string.
        try f.expect_stalled(get_descriptor(3, 0xee, 255));
        try f.open();
        const coding = try f.request(get_line_coding);
        try expectEqualSlices(u8, &coding_115200, coding.reply());

        for (0..131) |len| try f.expect_echo(pattern[0..len]);
        f.io().host.out_zero = true;
        try f.expect_echo("");
        try expect(!f.io().host.out_zero);
        try f.expect_echo(&pattern);
    }
}

test "a control read ends when the host has enough" {
    const S = struct {
        var f: Fixture(.foreground) = undefined;
    };
    const f = &S.f;
    try f.init();
    try f.enumerate();
    var long = get_descriptor(2, 0, 255);
    long.enough = 64;
    const transfer = try f.request(long);
    try expectEqual(.done, transfer.stage);
    try expectEqual(64, transfer.len);
    try f.run(100, 5);
    // The second packet was waiting.
    try expect(!f.io().status[0].in_ready and f.io().status[0].out_full);
    try f.expect_echo("next");
}

test "a lost handshake costs no data and repeats none" {
    inline for (dispatches) |dispatch| {
        const S = struct {
            var f: Fixture(dispatch) = undefined;
        };
        const f = &S.f;
        try f.init();
        try f.enumerate();
        f.io().host.lose_ack = 2;
        try f.expect_echo(pattern[0..150]);
        f.io().host.lose_ack = 0;
        const transfer = try f.request(get_descriptor(2, 0, 255));
        try expectEqual(.done, transfer.stage);
        try expectEqual(transfer.len, std.mem.readInt(u16, transfer.buffer[2..4], .little));
        f.io().host.lose_ack = 0;
        try f.expect_done(set_dtr(false));
        try f.expect_done(set_dtr(true));
        try f.expect_echo(pattern[0..70]);
    }
}

test "late memory accesses are counted" {
    const S = struct {
        var f: Fixture(.foreground) = undefined;
    };
    const f = &S.f;
    try f.init();
    for (0..2) |_| {
        f.io().raise(.{ .ram_access = true });
        try f.pass();
    }
    try f.pass();
    try expectEqual(2, f.device.late_accesses);
}

// EP0

test "a SETUP at any point of a request replaces it" {
    const firsts = [_]Request{
        get_descriptor(2, 0, 255),
        get_descriptor(1, 0, 18),
        set_line_coding(&coding_115200),
        get_line_coding,
        set_configuration(1),
        set_configuration(0),
        set_dtr(false),
        set_dtr(true),
        set_halt(0x82, true),
        set_halt(0x82, false),
        set_halt(0x01, false),
        allow_wakeup,
        unsupported,
        unsupported_write,
    };
    const After = struct {
        fn after(f: anytype) !void {
            const transfer = try f.finish();
            try expectEqual(.done, transfer.stage);
            if (transfer.request.data.len == 0) try expectEqual(18, transfer.len);
            try f.open();
            try f.expect_echo(pattern[0..70]);
        }
    };
    inline for (dispatches) |dispatch| {
        const S = struct {
            var f: Fixture(dispatch) = undefined;
        };
        const f = &S.f;
        try f.init();
        try f.enumerate();
        for ([_]Request{ get_descriptor(1, 0, 18), set_line_coding(&coding_1200) }) |second_request| {
            injected = second_request;
            for (firsts) |first| {
                // A class request has no answer without a configuration.
                if (second_request.data.len != 0 and std.mem.eql(u8, &first.setup, &set_configuration(0).setup)) continue;
                try sweep(f, first, inject_setup, After);
            }
        }
        // A slower CPU meets the SETUP packets at other places.
        injected = get_descriptor(1, 0, 18);
        for (slow_accesses) |access_ns| {
            f.io().access_ns = access_ns;
            for (firsts) |first| try sweep(f, first, inject_setup, After);
        }
    }
}

/// Up to a CPU that other interrupts hold off for longer than the host waits after a SETUP.
const slow_accesses = [_]u16{ 100, 170, 400, 2000 };

test "a control write that a SETUP replaces is taken whole or not at all, and without a STALL" {
    const After = struct {
        fn after(f: anytype) !void {
            try expectEqual(18, (try f.finish()).len);
            try expectEqual(0, f.io().stalls);
            const coding = (try f.request(get_line_coding)).reply();
            try expect(std.mem.eql(u8, coding, &coding_115200) or std.mem.eql(u8, coding, &coding_1200));
        }
    };
    const S = struct {
        var f: Fixture(.foreground) = undefined;
    };
    const f = &S.f;
    try f.init();
    try f.enumerate();
    injected = get_descriptor(1, 0, 18);
    for ([_]u16{50} ++ slow_accesses) |access_ns| {
        f.io().access_ns = access_ns;
        try sweep(f, set_line_coding(&coding_1200), inject_setup, After);
        try sweep(f, get_line_coding, inject_setup, After);
        try sweep(f, get_descriptor(2, 0, 255), inject_setup, After);
    }
}

test "calls for a request that a newer SETUP has replaced do nothing" {
    const S = struct {
        var f: Fixture(.foreground) = undefined;
    };
    const f = &S.f;
    const itf = &f.device.interface;
    for ([_]Request{ get_descriptor(1, 0, 18), set_line_coding(&coding_1200) }) |first| {
        try f.init();
        try f.enumerate();
        const model = f.io();
        model.host.request(first);
        f.wait_for_setup();
        try f.pass();
        try expect(itf.ep0_current());
        model.raise_endpoint(0, .{ .setup = true });
        try expect(!itf.ep0_current());
        const status = model.status[0];
        const armed = model.armed_in_at;
        try expectEqual(0, itf.ep_writev(.ep0, &.{"late"}));
        itf.ep_listen(.ep0, 64);
        try f.check();
        try expectEqual(status, model.status[0]);
        try expectEqual(armed, model.armed_in_at);
        try expect(itf.live());
    }
}

test "a second answer on top of one that waits takes the device off the bus" {
    const S = struct {
        var f: Fixture(.foreground) = undefined;
    };
    const f = &S.f;
    try f.init();
    try f.enumerate();
    const model = f.io();
    model.host.request(get_descriptor(1, 0, 18));
    f.wait_for_setup();
    try f.pass();
    try expectEqual(0, f.device.interface.ep_writev(.ep0, &.{"x"}));
    try expect(!model.is_attached());
}

test "a host that gives up after three tries loses no request that follows another" {
    const After = struct {
        fn after(f: anytype) !void {
            const transfer = try f.finish();
            try expectEqual(.done, transfer.stage);
            try expectEqual(18, transfer.len);
            try f.open();
            try f.expect_echo(pattern[0..70]);
        }
    };
    inline for (dispatches) |dispatch| {
        const S = struct {
            var f: Fixture(dispatch) = undefined;
        };
        const f = &S.f;
        try f.init();
        f.io().host.gives_up = true;
        try f.enumerate();
        injected = get_descriptor(1, 0, 18);
        for ([_]Request{
            set_dtr(false),            set_dtr(true),                   set_configuration(1),
            set_halt(0x82, false),     set_halt(0x01, true),            set_halt(0x01, false),
            get_descriptor(2, 0, 255), set_line_coding(&coding_115200),
        }) |first| try sweep(f, first, inject_setup, After);
    }
}

test "no answer to an old request meets the next one, whose SETUP comes at any time around the arm" {
    const S = struct {
        var f: Fixture(.foreground) = undefined;
        var copy: Fixture(.foreground) = undefined;
    };
    const f = &S.f;
    // An IN packet with an open OUT bank, an open OUT bank, a STALL, and a status.
    for ([_]Request{ get_descriptor(1, 0, 18), set_line_coding(&coding_1200), unsupported, set_dtr(true) }) |first| {
        try f.init();
        try f.enumerate();
        const model = f.io();
        // Slow enough that the next SETUP finds RXSTP clear.
        model.access_ns = 1_000;
        model.pending_ns = 10_000;
        model.host.request(first);
        f.wait_for_setup();
        S.copy = f.*;
        try f.pass();
        const unmasked_at = model.unmasked_at;
        // Both directions of a data stage: the host goes on as soon as it can.
        for ([_]Request{ get_descriptor(1, 0, 18), set_line_coding(&coding_115200) }) |second| {
            var met: usize = 0;
            for (0..500) |i| {
                f.* = S.copy;
                model.host.request(second);
                model.host.next_at = unmasked_at + 2_000 - 20 * i - Model.setup_ns;
                errdefer std.debug.print("RXSTP {} ns before the end of the arm, after {any}\n", .{ @as(i32, @intCast(20 * i)) - 2_000, first.setup });
                const setups = model.setups_taken;
                try expectEqual(.done, (try f.finish()).stage);
                try expectEqual(setups + 1, model.setups_taken);
                met += model.met_arms;
            }
            try expect(met > 10);
        }
    }
}

test "interrupts are masked for an EP0 arm for the same time whatever the answer is" {
    const S = struct {
        var f: Fixture(.foreground) = undefined;
    };
    const f = &S.f;
    try f.init();
    try f.enumerate();
    for ([_]Request{ set_dtr(false), get_descriptor(2, 0, 255), get_descriptor(1, 0, 18), set_line_coding(&coding_1200), unsupported }) |request| {
        f.io().longest_mask = 0;
        f.device.longest_arm = 0;
        _ = try f.request(request);
        // The accesses of the model take longer than those of the chip.
        try expect(f.io().longest_mask > driver.settle_ns and f.io().longest_mask < driver.next_token_ns);
        try expectEqual(f.io().longest_mask, f.device.longest_arm);
    }
}

test "an address counts when the host has seen its status, whatever follows" {
    const After = struct {
        fn after(f: anytype) !void {
            // The host keeps the old address if it gave the request up.
            try expectEqual(18, (try f.finish()).len);
            try expectEqual(f.io().host.address, f.io().address);
            try f.configure();
            try f.expect_echo("address");
        }
    };
    inline for (dispatches) |dispatch| {
        const S = struct {
            var f: Fixture(dispatch) = undefined;
        };
        const f = &S.f;
        try f.init();
        try f.reset();
        injected = get_descriptor(1, 0, 18);
        try sweep(f, set_address(9), inject_setup, After);
    }
}

test "a status that was taken counts also with the next SETUP beside it" {
    const S = struct {
        var f: Fixture(.foreground) = undefined;
    };
    const f = &S.f;
    try f.init();
    try f.reset();
    const model = f.io();
    model.host.request(set_address(9));
    f.wait_for_setup();
    try f.pass();
    while (model.host.address != 9) model.advance(100);
    try expectEqual(0, model.address);
    // At the old address, so that the SETUP arrives before the pass.
    model.host.address = 0;
    model.host.request(get_descriptor(1, 0, 18));
    model.host.next_at = model.now;
    model.advance(12_000);
    try expect(model.endpoint_events[0].complete_in and model.endpoint_events[0].setup);
    model.host.address = 9;
    try f.pass();
    try expectEqual(9, model.address);
    try expectEqual(18, (try f.finish()).len);
}

test "EP0 stalls data that no request can have, and takes the next SETUP" {
    inline for (dispatches) |dispatch| {
        const S = struct {
            var f: Fixture(dispatch) = undefined;
        };
        const f = &S.f;
        try f.init();
        try f.enumerate();
        try f.expect_stalled(unsupported);
        try f.expect_done(get_descriptor(1, 0, 18));
        try f.expect_stalled(unsupported_write);
        try f.expect_done(get_descriptor(1, 0, 18));
        // More data than the request has announced.
        try f.expect_stalled(.{ .setup = set_line_coding(&coding_1200).setup, .data = pattern[0..8] });
        try expectEqualSlices(u8, &coding_115200, (try f.request(get_line_coding)).reply());
        try f.expect_echo("still here");
    }
}

/// In place of core's controller, which looks for a newer SETUP and at the length itself.
const Listener = struct {
    model: *Model,
    packets: usize = 0,
    late: bool = false,
    var setup_at: usize = 0;

    pub fn on_bus_reset(_: *Listener, _: *usb.DeviceInterface) void {}
    pub fn on_setup_req(_: *Listener, itf: *usb.DeviceInterface, _: *const usb.types.SetupPacket) void {
        itf.ep_listen(.ep0, coding_1200.len);
    }
    pub fn on_ep0_status_in(_: *Listener, _: *usb.DeviceInterface) void {}
    pub fn on_suspend(_: *Listener, _: *usb.DeviceInterface) void {}
    pub fn on_resume(_: *Listener, _: *usb.DeviceInterface) void {}
    pub fn on_buffer(self: *Listener, _: *usb.DeviceInterface, comptime _: usb.types.Endpoint) void {
        self.packets += 1;
        // The driver has looked for a SETUP, and then for a reset.
        if (self.model.endpoint_events[0].setup and self.model.accesses - setup_at > 2) self.late = true;
    }
    fn raise_setup(model: *Model) void {
        setup_at = model.accesses;
        model.raise_endpoint(0, .{ .setup = true });
    }
};

test "core gets no data packet that is too long or that a newer SETUP can have changed" {
    const Device = driver.Device(Model, .{ .max_endpoint = 2 });
    const S = struct {
        var device: Device = undefined;
        var copy: Device = undefined;
    };
    const model = &S.device.io;
    for ([_][]const u8{ &coding_1200, pattern[0..8] }) |data| {
        S.device = .{};
        try S.device.init();
        var class: Listener = .{ .model = model };
        model.host.request(.{ .setup = set_line_coding(&coding_1200).setup, .data = data });
        while (!model.endpoint_events[0].complete_out) {
            model.advance(5000);
            if (model.endpoint_events[0].setup) S.device.poll(&class);
            if (model.now > 1 << 40) return error.NoAnswer;
        }
        S.copy = S.device;
        S.device.poll(&class);
        try expectEqual(@as(usize, if (data.len == coding_1200.len) 1 else 0), class.packets);
        const last = model.accesses;
        for (S.copy.io.accesses + 1..last) |at| {
            S.device = S.copy;
            model.action = .{ .at = at, .function = Listener.raise_setup };
            S.device.poll(&class);
            try expect(!class.late);
        }
    }
}

test "a completion of before the arm does not stand for the status" {
    const S = struct {
        var f: Fixture(.foreground) = undefined;
        var copy: Fixture(.foreground) = undefined;
        fn complete(model: *Model) void {
            model.raise_endpoint(0, .{ .complete_in = true });
        }
    };
    const f = &S.f;
    try f.init();
    try f.reset();
    const model = f.io();
    model.host.request(set_address(9));
    f.wait_for_setup();
    S.copy = f.*;
    try f.pass();
    // The driver clears the flag, looks for a SETUP and a reset, and arms. A call of the model takes two accesses.
    const last = model.armed_in_at - 6;
    try expect(last > S.copy.io().accesses + 10);
    for (S.copy.io().accesses + 1..last + 1) |at| {
        f.* = S.copy;
        model.action = .{ .at = at, .function = S.complete };
        // Without the host, which would take the status.
        model.host.control = null;
        try f.pass();
        try f.pass();
        try expectEqual(0, model.address);
    }
}

// Bus reset

test "a bus reset at any point of a request starts afresh" {
    const After = struct {
        fn after(f: anytype) !void {
            // The host waits for 10 ms, and the pass has to come within it.
            try f.run(9_000, 500);
            try expectEqual(0, f.io().address);
            try expect(f.serial() == null);
            try expect(f.device.interface.live());
            try f.configure();
            try f.expect_echo(pattern[0..70]);
        }
    };
    const firsts = [_]Request{
        get_descriptor(2, 0, 255), set_line_coding(&coding_115200), set_configuration(1),
        set_dtr(false),            set_dtr(true),                   set_halt(0x82, false),
        set_halt(0x01, false),     unsupported,
    };
    inline for (dispatches) |dispatch| {
        const S = struct {
            var f: Fixture(dispatch) = undefined;
        };
        const f = &S.f;
        for (Variant.all) |variant| {
            try f.init();
            f.io().variant = variant;
            try f.enumerate();
            f.io().host.out = &pattern;
            for (firsts) |first| try sweep(f, first, inject_reset, After);
        }
    }
}

test "a SETUP that is latched beside a bus reset is from before it" {
    const S = struct {
        var f: Fixture(.foreground) = undefined;
    };
    const f = &S.f;
    try f.init();
    try f.enumerate();
    const model = f.io();
    model.host.request(set_configuration(0));
    f.wait_for_setup();
    const flags = model.endpoint_events[0];
    model.host.reset_bus(model);
    model.endpoint_events[0] = flags;
    const start = model.now;
    try f.pass();
    try expect(!model.endpoint_events[0].setup and f.is_control_closed());
    // The reset has closed the endpoints, so the pass has nothing to withdraw.
    try expect(model.now - start < 100_000);
    try f.run(10_000, 200);
    try f.configure();
    try f.expect_echo("after the reset");
}

test "an EP0 arm that meets a bus reset is withdrawn in the same pass" {
    const S = struct {
        var f: Fixture(.foreground) = undefined;
        var copy: Fixture(.foreground) = undefined;
    };
    const f = &S.f;
    for ([_]Request{ get_descriptor(1, 0, 18), set_dtr(true) }) |request| {
        try f.init();
        try f.enumerate();
        const model = f.io();
        model.host.request(request);
        f.wait_for_setup();
        S.copy = f.*;
        try f.pass();
        const armed = model.armed_in_at;
        f.* = S.copy;
        model.action = .{ .at = armed + 1, .function = inject_reset };
        try f.pass();
        try expect(model.events.reset);
        try expect(f.is_control_closed());
    }
}

test "a second bus reset at any point of the pass that serves the first is served too" {
    inline for (dispatches) |dispatch| {
        const S = struct {
            var f: Fixture(dispatch) = undefined;
            var copy: Fixture(dispatch) = undefined;
        };
        const f = &S.f;
        try f.init();
        try f.enumerate();
        f.io().host.reset_bus(f.io());
        S.copy = f.*;
        var at = f.io().accesses + 1;
        while (true) : (at += 1) {
            f.* = S.copy;
            f.io().action = .{ .at = at, .function = inject_reset };
            errdefer std.debug.print("access {}\n", .{at - S.copy.io().accesses});
            try f.pass();
            if (f.io().action != null) break;
            try f.run(10_000, 200);
            try expect(f.io().endpoint_enables[0].setup);
            try f.configure();
            try f.expect_echo("again");
        }
        try expect(at > S.copy.io().accesses + 25);
    }
}

test "a suspend beside a bus reset is not reported to a configuration that is revoked" {
    const S = struct {
        var f: Fixture(.foreground) = undefined;
        var copy: Fixture(.foreground) = undefined;
        fn act(model: *Model) void {
            model.host.reset_bus(model);
            model.raise(.{ .suspended = true });
        }
    };
    const f = &S.f;
    try f.init();
    try f.enumerate();
    const model = f.io();
    model.host.request(set_dtr(false));
    f.wait_for_setup();
    S.copy = f.*;
    var at = model.accesses + 1;
    while (true) : (at += 1) {
        f.* = S.copy;
        model.action = .{ .at = at, .function = S.act };
        const before = suspends;
        try f.pass();
        if (model.action != null) break;
        if (!f.device.interface.live()) try expectEqual(before, suspends);
    }
}

test "a call from the foreground that meets a bus reset revokes the configuration" {
    inline for (dispatches) |dispatch| {
        const S = struct {
            var f: Fixture(dispatch) = undefined;
        };
        const f = &S.f;
        inline for (.{ "write", "read", "listen", "halt" }) |call| {
            try f.init();
            try f.enumerate();
            f.app = .idle;
            f.io().host.reset_bus(f.io());
            const itf = &f.device.interface;
            if (comptime std.mem.eql(u8, call, "write")) {
                try expectEqual(0, itf.ep_writev(.ep2, &.{"abc"}));
            } else if (comptime std.mem.eql(u8, call, "read")) {
                try expectEqual(0, itf.ep_readv(.ep1, &.{&f.buffer}));
            } else if (comptime std.mem.eql(u8, call, "listen")) {
                itf.ep_listen(.ep1, 64);
            } else {
                try std.testing.expectError(error.Unavailable, itf.ep_halt(.in(.ep2)));
            }
            try expectEqual(.unavailable, itf.lifetime);
            const accesses = f.io().accesses;
            try expectEqual(0, itf.ep_writev(.ep2, &.{"abc"}));
            itf.ep_listen(.ep1, 64);
            try expectEqual(accesses, f.io().accesses);
            f.app = .echo;
            try f.run(10_000, 200);
            try expect(itf.live());
            try f.configure();
            try f.expect_echo("again");
        }
    }
}

// Terminal sessions

test "a terminal that closes and opens during traffic gets no old byte and loses no new one" {
    inline for (dispatches) |dispatch| {
        const S = struct {
            var f: Fixture(dispatch) = undefined;
        };
        const f = &S.f;
        try f.init();
        try f.enumerate();
        for (0..150) |offset| {
            const host = &f.io().host;
            f.app = .stream;
            host.out = pattern[0..200];
            host.received_len = 0;
            try f.run(300, 1);
            f.io().advance(offset * 700);
            errdefer std.debug.print("closed at offset {}\n", .{offset});
            try f.expect_done(set_dtr(false));
            for (host.received[0..host.received_len], 0..) |byte, i| try expectEqual(@as(u8, @truncate(i)), byte);
            try f.run(200, 5);
            const closed = host.received_len;
            try f.run(300, 5);
            try expectEqual(closed, host.received_len);
            // What the host sent to the closed terminal is dropped.
            while (host.out.len != 0) try f.step(5);
            try f.run(50, 5);
            f.app = .echo;
            try f.expect_done(set_dtr(true));
            try f.expect_echo(pattern[offset..][0..100]);
        }
    }
}

test "ep_retire accounts for an IN packet once, with either toggle" {
    const Case = enum { idle, waiting, taken, taken_during_the_guard };
    const S = struct {
        var f: Fixture(.foreground) = undefined;
    };
    const f = &S.f;
    for ([_]usize{ 0, 1 }) |packets| for (std.enums.values(Case)) |case| {
        try f.init();
        try f.enumerate();
        f.app = .idle;
        const model = f.io();
        const itf = &f.device.interface;
        for (0..packets) |_| {
            try expectEqual(1, itf.ep_writev(.ep2, &.{"x"}));
            try f.run(200, 5);
        }
        model.host.received_len = 0;
        model.host.reads = false;
        if (case != .idle) try expectEqual(3, itf.ep_writev(.ep2, &.{ "o", "ld" }));
        switch (case) {
            .idle, .waiting => {},
            .taken => {
                model.host.reads = true;
                model.advance(200_000);
                model.host.reads = false;
            },
            .taken_during_the_guard => {
                // The host's packet starts before the withdrawal.
                model.host.reads = true;
                model.host.next_at = model.now;
                model.advance(1);
                model.host.reads = false;
            },
        }
        try itf.ep_retire(.in(.ep2), null);
        try f.check();
        try expect(!model.endpoint_events[2].complete_in);
        try f.run(200, 5);
        model.host.reads = true;
        try expectEqual(3, itf.ep_writev(.ep2, &.{"new"}));
        try f.run(200, 5);
        const taken = case == .taken or case == .taken_during_the_guard;
        try expectEqualSlices(u8, if (taken) "oldnew" else "new", model.host.received[0..model.host.received_len]);
    };
}

test "ep_retire drops an OUT packet and listens for the next one, with either toggle" {
    const S = struct {
        var f: Fixture(.foreground) = undefined;
    };
    const f = &S.f;
    for ([_]usize{ 0, 1 }) |packets| for ([_]enum { none, latched, held }{ .none, .latched, .held }) |old| {
        try f.init();
        try f.enumerate();
        const model = f.io();
        if (packets == 1) try f.expect_echo("x");
        f.app = .idle;
        if (old != .none) {
            model.host.out = "old";
            model.advance(200_000);
            if (old == .held) try f.pass();
        }
        const itf = &f.device.interface;
        try itf.ep_retire(.out(.ep1), 64);
        try f.check();
        try expect(!model.endpoint_events[1].complete_out);
        model.host.out = "new";
        model.advance(200_000);
        try f.pass();
        try expectEqual(0, model.host.out.len);
        try expectEqual(3, itf.ep_readv(.ep1, &.{&f.buffer}));
        try expectEqualSlices(u8, "new", f.buffer[0..3]);
    };
}

test "a bus reset at any point of ep_retire or ep_close_all is Unavailable or harmless" {
    const S = struct {
        var f: Fixture(.foreground) = undefined;
        var copy: Fixture(.foreground) = undefined;
    };
    const f = &S.f;
    try f.init();
    try f.enumerate();
    f.app = .idle;
    const itf = &f.device.interface;
    f.io().host.reads = false;
    try expectEqual(1, itf.ep_writev(.ep2, &.{"x"}));
    S.copy = f.*;
    for ([_]enum { retire_in, retire_out, close }{ .retire_in, .retire_out, .close }) |call| {
        var k: usize = 1;
        while (true) : (k += 1) {
            f.* = S.copy;
            const model = f.io();
            model.action = .{ .at = model.accesses + k, .function = inject_reset };
            errdefer std.debug.print("{t}, access {}\n", .{ call, k });
            const result = switch (call) {
                .retire_in => itf.ep_retire(.in(.ep2), null),
                .retire_out => itf.ep_retire(.out(.ep1), 64),
                .close => itf.vtable.ep_close_all.?(itf),
            };
            try f.check();
            if (model.action != null) {
                model.action = null;
                try result;
                break;
            }
            // Nothing comes after the last look.
            if (call != .close and model.accesses - S.copy.device.io.accesses > k)
                try std.testing.expectError(error.Unavailable, result);
            f.app = .echo;
            try f.run(10_000, 200);
            try f.configure();
            try f.expect_echo("again");
        }
        try expect(k > 20);
    }
}

test "the end of a session waits once for each bank that the controller has" {
    const S = struct {
        var f: Fixture(.foreground) = undefined;
    };
    const f = &S.f;
    try f.init();
    try f.enumerate();
    const model = f.io();
    f.app = .idle;
    model.host.reads = false;
    for ([_]bool{ true, false }) |has_packet| {
        if (has_packet) try expectEqual(1, f.device.interface.ep_writev(.ep2, &.{"x"}));
        model.host.request(set_dtr(false));
        f.wait_for_setup();
        const start = model.now;
        try f.pass();
        const duration = model.now - start;
        const least: u64 = if (has_packet) 200_000 else 100_000;
        try expect(duration > least and duration < least + 50_000);
        _ = try f.finish();
        try f.expect_done(set_dtr(true));
    }
}

/// In place of core's controller: a class that starts a new session at each SETUP, as slowly as a class can.
const Restarting = struct {
    model: *Model,
    call: enum { retire, clear_halt, listen },
    accepted_early: bool = false,

    pub fn on_bus_reset(_: *Restarting, itf: *usb.DeviceInterface) void {
        itf.lifetime = .live;
    }
    pub fn on_setup_req(self: *Restarting, itf: *usb.DeviceInterface, _: *const usb.types.SetupPacket) void {
        switch (self.call) {
            .retire => itf.ep_retire(.out(.ep1), 64) catch return,
            .clear_halt => itf.vtable.ep_set_stall.?(itf, .out(.ep1), .clear_and_retire_out) catch return,
            .listen => itf.ep_listen(.ep1, 64),
        }
        self.model.host.out_toggle = @intFromBool(self.model.status[1].toggle_out);
        self.model.host.out = "from before the status";
        self.model.advance(300_000);
        self.accepted_early = self.model.host.out.len == 0;
        _ = itf.ep_writev(.ep0, &.{""});
    }
    pub fn on_ep0_status_in(_: *Restarting, _: *usb.DeviceInterface) void {}
    pub fn on_suspend(_: *Restarting, _: *usb.DeviceInterface) void {}
    pub fn on_resume(_: *Restarting, _: *usb.DeviceInterface) void {}
    pub fn on_buffer(_: *Restarting, _: *usb.DeviceInterface, comptime _: usb.types.Endpoint) void {}
};

test "a listen that is made inside a SETUP dispatch takes no packet before the dispatch ends" {
    inline for (dispatches) |dispatch| {
        const Device = driver.Device(Model, .{ .max_endpoint = 2, .dispatch = dispatch });
        const S = struct {
            var device: Device = undefined;
        };
        const model = &S.device.io;
        for (std.enums.values(@FieldType(Restarting, "call"))) |call| {
            S.device = .{};
            try S.device.init();
            var class: Restarting = .{ .model = model, .call = call };
            Prompt.open(&S.device.interface);
            model.unused = @splat(@splat(false));
            if (call != .listen) S.device.interface.ep_listen(.ep1, 64);
            model.host.request(set_dtr(true));
            while (!model.endpoint_events[0].setup) model.advance(1000);
            S.device.poll(&class);
            try expect(!class.accepted_early);
            model.advance(200_000);
            // It waited, and has not been lost.
            try expectEqual(0, model.host.out.len);
            try expect(model.endpoint_events[1].complete_out);
            try expectEqual(null, model.failure);
        }
    }
}

// Halt

test "a halt keeps what is armed or waiting, and a clear starts at DATA0" {
    inline for (dispatches) |dispatch| for (stalled_out_variants) |variant| {
        const S = struct {
            var f: Fixture(dispatch) = undefined;
        };
        const f = &S.f;
        try f.init();
        f.io().variant = variant;
        try f.enumerate();
        const model = f.io();
        const host = &model.host;
        for (0..60) |offset| {
            errdefer std.debug.print("{t}, offset {}\n", .{ variant.stalled_out, offset });
            host.received_len = 0;
            host.out = pattern[0..130];
            try f.run(@intCast(1 + offset * 7), 1);
            // The host sends the packet again that met the STALL.
            try f.expect_done(set_halt(0x82, true));
            try f.run(200, 5);
            try f.expect_done(set_halt(0x82, false));
            while (host.received_len < 130) {
                try f.step(5);
                if (model.now > 1 << 40) return error.NoAnswer;
            }
            try expectEqualSlices(u8, pattern[0..130], host.received[0..130]);

            try f.run(200, 5);
            host.received_len = 0;
            host.out = pattern[0..130];
            try f.run(@intCast(1 + offset * 7), 1);
            try f.expect_done(set_halt(0x01, true));
            try f.run(200, 5);
            const sent = 130 - host.out.len;
            try expect(host.out.len == 0 or host.out_stalled);
            const rest = host.out;
            host.out = "";
            try f.run(200, 5);
            try f.expect_done(set_halt(0x01, false));
            host.out = rest;
            try f.run(1000, 5);
            try expectEqual(0, host.out.len);
            try expect(sent <= 130);
            try expectEqualSlices(u8, pattern[0..130], host.received[0..host.received_len]);
        }
    };
}

/// What a packet that gets a STALL can do to an open bank.
const stalled_out_variants = [_]Variant{ .{}, .{ .stalled_out = .counted }, .{ .stalled_out = .discarded } };

test "a listen of a halted endpoint opens at the clear" {
    const S = struct {
        var f: Fixture(.foreground) = undefined;
    };
    const f = &S.f;
    for (stalled_out_variants) |variant| for ([_]enum { listen, retire }{ .listen, .retire }) |call| {
        try f.init();
        f.io().variant = variant;
        try f.enumerate();
        f.app = .idle;
        const model = f.io();
        const itf = &f.device.interface;
        if (call == .listen) {
            // The class has the packet, and does not listen.
            model.host.out = "x";
            try f.run(100, 5);
            try expectEqual(1, itf.ep_readv(.ep1, &.{&f.buffer}));
        }
        const set_stall = itf.vtable.ep_set_stall.?;
        try set_stall(itf, .out(.ep1), .set);
        switch (call) {
            .listen => itf.ep_listen(.ep1, 64),
            .retire => try itf.ep_retire(.out(.ep1), 64),
        }
        model.host.out = "refused";
        try f.run(100, 5);
        try expect(model.host.out_stalled and model.status[1].out_full);
        try set_stall(itf, .out(.ep1), .clear);
        model.host.out_stalled = false;
        model.host.out_toggle = 0;
        model.host.out = "taken";
        try f.run(100, 5);
        try expectEqual(5, itf.ep_readv(.ep1, &.{&f.buffer}));
        try expectEqualSlices(u8, "taken", f.buffer[0..5]);
    };
}

test "a halt or a clear beside a packet that has just ended loses nothing and repeats nothing" {
    const S = struct {
        var f: Fixture(.foreground) = undefined;
    };
    const f = &S.f;
    for ([_]u8{ 0x82, 0x01 }) |endpoint| for ([_]bool{ false, true }) |halts_first| for ([_]usize{ 0, 1 }) |packets| {
        for (0..120) |us| {
            errdefer std.debug.print("endpoint {x}, halted {}, {} packets, {} us\n", .{ endpoint, halts_first, packets, us });
            try f.init();
            try f.enumerate();
            for (0..packets) |_| try f.expect_echo("x");
            f.app = .idle;
            const model = f.io();
            const host = &model.host;
            const runtime = f.serial().?;
            host.received_len = 0;
            if (endpoint == 0x01) {
                host.out = "first";
            } else {
                try expectEqual(5, f.device.interface.ep_writev(.ep2, &.{"first"}));
            }
            model.advance(us * 1000);
            // No pass until the request is there too, so that it finds the completion of a packet that has just ended.
            host.request(set_halt(endpoint, halts_first));
            f.wait_for_setup();
            try expectEqual(.done, (try f.finish()).stage);
            if (halts_first) try f.expect_done(set_halt(endpoint, false));
            try f.run(100, 5);
            if (endpoint == 0x01) {
                try expectEqual(0, host.out.len);
                host.out = "second";
                try f.run(200, 5);
                f.len = 0;
                for (0..6) |_| {
                    f.len += runtime.read(f.buffer[f.len..]);
                    try f.run(100, 5);
                }
                try expectEqualSlices(u8, "firstsecond", f.buffer[0..f.len]);
            } else {
                try expectEqual(6, f.device.interface.ep_writev(.ep2, &.{"second"}));
                try f.run(200, 5);
                try expectEqualSlices(u8, "firstsecond", host.received[0..host.received_len]);
            }
        }
    };
}

test "clear_and_retire_out drops a packet that was not reported, and keeps one that was" {
    const S = struct {
        var f: Fixture(.foreground) = undefined;
    };
    const f = &S.f;
    for ([_]bool{ false, true }) |reported| {
        try f.init();
        try f.enumerate();
        f.app = .idle;
        const model = f.io();
        model.host.out = "old";
        model.advance(200_000);
        if (reported) try f.pass();
        const itf = &f.device.interface;
        try itf.vtable.ep_set_stall.?(itf, .out(.ep1), .set);
        try itf.vtable.ep_set_stall.?(itf, .out(.ep1), .clear_and_retire_out);
        try f.check();
        model.host.out_toggle = 0;
        model.host.out = "new";
        model.advance(200_000);
        try f.pass();
        try expectEqual(3, itf.ep_readv(.ep1, &.{&f.buffer}));
        try expectEqualSlices(u8, if (reported) "old" else "new", f.buffer[0..3]);
        try expectEqual(if (reported) @as(usize, 3) else 0, model.host.out.len);
    }
}

test "a host packet at any point of a session's end or a halt's is counted once" {
    const S = struct {
        var f: Fixture(.foreground) = undefined;
        var copy: Fixture(.foreground) = undefined;
        fn inject(model: *Model) void {
            const host = &model.host;
            host.reads = true;
            host.in_stalled = false;
            host.out = "from the host";
            host.out_stalled = false;
            host.next_at = @min(host.next_at, model.now);
        }
    };
    const f = &S.f;
    const model = f.io();
    const host = &model.host;
    for (stalled_out_variants) |variant| for ([_]Request{ set_dtr(false), set_halt(0x82, true), set_halt(0x82, false), set_halt(0x01, true), set_halt(0x01, false) }) |request| for ([_]usize{ 0, 1 }) |packets| {
        const halted = request.setup[4];
        const clears = request.setup[1] == 1;
        try f.init();
        model.variant = variant;
        try f.enumerate();
        // The toggles start with either value.
        for (0..packets) |_| try f.expect_echo("x");
        f.app = .idle;
        host.reads = false;
        host.received_len = 0;
        try expectEqual(3, f.device.interface.ep_writev(.ep2, &.{"old"}));
        if (clears) try f.expect_done(set_halt(halted, true));
        model.host.request(request);
        f.wait_for_setup();
        S.copy = f.*;
        var at = model.accesses + 1;
        while (true) : (at += 1) {
            f.* = S.copy;
            model.action = .{ .at = at, .function = S.inject };
            errdefer std.debug.print("{any}, access {}\n", .{ request.setup, at - S.copy.io().accesses });
            try f.pass();
            const finished = model.action != null;
            model.action = null;
            // The host's packet is on the bus, or NAKed. EP0 goes first after it.
            try expectEqual(.done, (try f.finish()).stage);
            if (request.setup[1] == 0x22) {
                try f.run(200, 5);
                try expect(host.received_len == 0 or std.mem.eql(u8, "old", host.received[0..host.received_len]));
                // The class has dropped what came for the old terminal.
                S.inject(model);
                host.out = "";
                f.app = .echo;
                try f.run(100, 5);
                try f.expect_done(set_dtr(true));
                host.received_len = 0;
            } else {
                // A halt loses nothing.
                if (!clears) try f.expect_done(set_halt(halted, false));
                host.reads = true;
                try f.run(300, 5);
                try expectEqualSlices(u8, "old", host.received[0..host.received_len]);
                try expectEqual(0, host.out.len);
                const sent: usize = if (finished) 0 else "from the host".len;
                // The class takes a packet over in one call, and delivers it in the next.
                _ = f.serial().?.read(&.{});
                try expectEqual(sent, f.serial().?.read(&f.buffer));
                try expectEqualSlices(u8, "from the host"[0..sent], f.buffer[0..sent]);
                f.app = .echo;
            }
            try f.expect_echo(pattern[0..70]);
            if (finished) break;
        }
    };
}

// Data endpoints

/// In place of core's controller: a class that answers each packet inside its callback.
const Prompt = struct {
    model: *Model,
    received: [8]u8 = undefined,
    received_len: usize = 0,
    sent: usize = 0,
    calls: usize = 0,
    /// What the host sends as soon as the class listens again.
    next: []const u8 = "bcd",
    /// In a callback: the call after which the host resets the bus.
    reset_at: usize = 0,

    pub fn on_bus_reset(_: *Prompt, itf: *usb.DeviceInterface) void {
        itf.lifetime = .live;
    }
    pub fn on_setup_req(_: *Prompt, _: *usb.DeviceInterface, _: *const usb.types.SetupPacket) void {}
    pub fn on_ep0_status_in(_: *Prompt, _: *usb.DeviceInterface) void {}
    pub fn on_suspend(_: *Prompt, _: *usb.DeviceInterface) void {}
    pub fn on_resume(_: *Prompt, _: *usb.DeviceInterface) void {}
    pub fn on_buffer(self: *Prompt, itf: *usb.DeviceInterface, comptime ep: usb.types.Endpoint) void {
        self.calls += 1;
        if (self.calls == self.reset_at) self.model.host.reset_bus(self.model);
        if (ep.num == .ep1 and ep.dir == .out) {
            self.received_len += itf.ep_readv(.ep1, &.{self.received[self.received_len..]});
            itf.ep_listen(.ep1, 64);
            const len = @min(self.next.len, 1);
            self.model.host.out = self.next[0..len];
            self.next = self.next[len..];
        } else if (ep.num == .ep1 and self.sent < 4) {
            self.sent += itf.ep_writev(.ep1, &.{&.{'0' + @as(u8, @intCast(self.sent))}});
        }
        // Long enough for the next packet.
        self.model.advance(200_000);
    }

    fn open(itf: *usb.DeviceInterface) void {
        for ([_]usb.types.Endpoint{ .out(.ep1), .in(.ep1) }) |endpoint| itf.ep_open(&.{
            .endpoint = endpoint,
            .attributes = .{ .transfer_type = .Bulk, .usage = .data },
            .max_packet_size = .from(64),
            .interval = 0,
        });
    }
};

test "a packet that arrives inside the callback of the last one is not lost, and none follows a bus reset" {
    const Device = driver.Device(Model, .{ .max_endpoint = 2 });
    const S = struct {
        var device: Device = undefined;
    };
    const model = &S.device.io;
    const itf = &S.device.interface;
    for (0..3) |reset_at| {
        S.device = .{};
        try S.device.init();
        var class: Prompt = .{ .model = model, .reset_at = reset_at };
        model.host.sends_frames = false;
        Prompt.open(itf);
        itf.ep_listen(.ep1, 64);
        class.sent += itf.ep_writev(.ep1, &.{"0"});
        model.host.in_endpoint = 1;
        model.host.reads = true;
        model.host.out = "a";
        model.advance(200_000);
        for (0..8) |_| {
            S.device.poll(&class);
            if (reset_at != 0 and class.calls >= reset_at) {
                // Both directions had a completion.
                try expectEqual(reset_at, class.calls);
                try expect(!itf.live());
                break;
            }
        } else {
            try expectEqualSlices(u8, "abcd", class.received[0..class.received_len]);
            try expectEqualSlices(u8, "0123", model.host.received[0..model.host.received_len]);
        }
        if (model.failure) |rule| {
            std.debug.print("{s}\n", .{rule});
            return error.RuleBroken;
        }
    }
}

/// In place of core's controller: a class that replaces its packet for the host when it hears from it.
const Replacing = struct {
    model: *Model,
    replaced: bool = false,
    /// Completions of the packets for the host, and how many of them came while the controller still had one.
    completions: usize = 0,
    early: usize = 0,

    pub fn on_bus_reset(_: *Replacing, _: *usb.DeviceInterface) void {}
    pub fn on_setup_req(_: *Replacing, _: *usb.DeviceInterface, _: *const usb.types.SetupPacket) void {}
    pub fn on_ep0_status_in(_: *Replacing, _: *usb.DeviceInterface) void {}
    pub fn on_suspend(_: *Replacing, _: *usb.DeviceInterface) void {}
    pub fn on_resume(_: *Replacing, _: *usb.DeviceInterface) void {}
    pub fn on_buffer(self: *Replacing, itf: *usb.DeviceInterface, comptime ep: usb.types.Endpoint) void {
        if (ep.dir == .in) {
            self.completions += 1;
            self.early += @intFromBool(self.model.status[1].in_ready);
        } else if (ep.num == .ep1) {
            itf.ep_retire(.in(.ep1), null) catch return;
            self.replaced = itf.ep_writev(.ep1, &.{"new"}) == 3;
        }
    }
};

test "a callback that withdraws the packet for the host withdraws its completion too" {
    const Device = driver.Device(Model, .{ .max_endpoint = 2 });
    const S = struct {
        var device: Device = undefined;
    };
    const model = &S.device.io;
    const itf = &S.device.interface;
    S.device = .{};
    try S.device.init();
    var class: Replacing = .{ .model = model };
    model.host.sends_frames = false;
    Prompt.open(itf);
    itf.ep_listen(.ep1, 64);
    try expectEqual(3, itf.ep_writev(.ep1, &.{"old"}));
    model.host.in_endpoint = 1;
    model.host.reads = true;
    model.host.out = "a";
    model.advance(200_000);
    model.host.reads = false;
    // Both directions have a completion when the pass begins.
    try expect(model.endpoint_events[1].complete_out and model.endpoint_events[1].complete_in);
    S.device.poll(&class);
    try expect(class.replaced);
    try expectEqual(0, class.completions);
    model.host.reads = true;
    model.advance(200_000);
    S.device.poll(&class);
    try expectEqual(1, class.completions);
    try expectEqual(0, class.early);
    try expectEqualSlices(u8, "oldnew", model.host.received[0..model.host.received_len]);
    try expectEqual(null, model.failure);
}

test "a new configuration does not send what the old one had in its bank" {
    const S = struct {
        var f: Fixture(.foreground) = undefined;
    };
    const f = &S.f;
    try f.init();
    try f.enumerate();
    f.app = .idle;
    const host = &f.io().host;
    host.reads = false;
    try expectEqual(3, f.device.interface.ep_writev(.ep2, &.{"old"}));
    try f.expect_done(set_configuration(1));
    const packets = host.in_packets;
    host.reads = true;
    try f.run(500, 5);
    try expectEqual(packets, host.in_packets);
}

test "an endpoint opens idle and at DATA0, whatever the controller made of its status before" {
    const S = struct {
        var f: Fixture(.foreground) = undefined;
    };
    const f = &S.f;
    for (Variant.all) |variant| {
        try f.init();
        const model = f.io();
        model.variant = variant;
        for (0..2) |_| {
            try f.reset();
            for (0..2) |_| {
                Prompt.open(&f.device.interface);
                try expectEqual(driver.EndpointStatus{ .out_full = true }, model.status[1]);
                f.device.interface.vtable.ep_close_all.?(&f.device.interface);
            }
        }
        try f.check();
    }
}

test "a data packet longer than the listen is dropped" {
    const S = struct {
        var f: Fixture(.foreground) = undefined;
    };
    const f = &S.f;
    try f.init();
    try f.enumerate();
    f.app = .idle;
    const model = f.io();
    const itf = &f.device.interface;
    try itf.ep_retire(.out(.ep1), 8);
    model.host.out = pattern[0..9];
    try f.run(200, 5);
    try expectEqual(0, model.host.out.len);
    try expectEqual(0, itf.ep_readv(.ep1, &.{&f.buffer}));
    model.host.out = pattern[20..28];
    try f.run(200, 5);
    try expectEqual(8, itf.ep_readv(.ep1, &.{ f.buffer[0..3], f.buffer[3..8] }));
    try expectEqualSlices(u8, pattern[20..28], f.buffer[0..8]);
    try expectEqual(0, itf.ep_readv(.ep1, &.{&f.buffer}));
}

test "a write to a busy endpoint takes the device off the bus, and it comes back by itself" {
    inline for (dispatches) |dispatch| {
        const S = struct {
            var f: Fixture(dispatch) = undefined;
        };
        const f = &S.f;
        for ([_]enum { write, listen }{ .write, .listen }) |call| {
            try f.init();
            try f.enumerate();
            const model = f.io();
            const itf = &f.device.interface;
            f.app = .idle;
            model.host.reads = false;
            switch (call) {
                .write => {
                    try expectEqual(1, itf.ep_writev(.ep2, &.{"x"}));
                    try expectEqual(0, itf.ep_writev(.ep2, &.{"y"}));
                },
                .listen => itf.ep_listen(.ep1, 64),
            }
            try expectEqual(.detached, itf.lifetime);
            try expect(!model.is_attached());
            const accesses = model.accesses;
            try expectEqual(0, itf.ep_writev(.ep2, &.{"y"}));
            itf.ep_listen(.ep1, 64);
            try expectEqual(0, itf.ep_readv(.ep1, &.{&f.buffer}));
            try std.testing.expectError(error.Unavailable, itf.ep_halt(.in(.ep2)));
            try expectEqual(accesses, model.accesses);
            // Nothing but the interrupt, or the next poll, gets it back.
            while (model.attachments == 1) try f.step(100);
            try expect(f.controller.drivers() == null and itf.live());
            f.app = .echo;
            try f.enumerate();
            try f.expect_echo("again");
        }
    }
}

test "a restart of a suspended device begins awake" {
    inline for (dispatches) |dispatch| {
        const S = struct {
            var f: Fixture(dispatch) = undefined;
        };
        const f = &S.f;
        for ([_]BusCase{ .suspended, .waking }) |case| {
            try f.init();
            try f.enumerate();
            try enter_bus_case(f, case);
            f.device.interface.ep_listen(.ep1, 64);
            f.io().host.sends_frames = true;
            while (f.io().attachments == 1) try f.step(100);
            try expectEqual(.awake, f.device.bus_state);
            try expectEqual(driver.Events{ .reset = true, .suspended = true }, f.io().enables);
            try expect(!f.controller.suspended());
        }
    }
}

test "a restart that fails leaves the device stopped" {
    inline for (dispatches) |dispatch| {
        const S = struct {
            var f: Fixture(dispatch) = undefined;
        };
        const f = &S.f;
        try f.init();
        try f.enumerate();
        f.app = .idle;
        f.device.interface.ep_listen(.ep1, 64);
        f.io().fault = .reset_hangs;
        try f.pass();
        try expect(!f.io().is_attached() and !f.io().line_enabled);
        try expect(!f.device.interface.live());
        try f.pass();
        f.io().fault = .none;
        try f.device.init();
        f.app = .echo;
        try f.enumerate();
        try f.expect_echo("again");
    }
}

// Suspend

const BusCase = enum { awake, awake_until_next_frame, suspended, waking, waking_after_signal };

fn enter_bus_case(f: anytype, case: BusCase) !void {
    const model = f.io();
    f.app = .idle;
    try f.expect_done(allow_wakeup);
    model.host.reads = false;
    if (case == .awake) return;
    if (case == .awake_until_next_frame) {
        if (@TypeOf(f.*) == Fixture(.interrupt)) f.device.wake_at_next_frame();
        return;
    }
    model.host.sends_frames = false;
    model.host.answers_wakeup = false;
    try f.run(3_500, 20);
    try expectEqual(.suspended, f.device.bus_state);
    if (case == .suspended) return;
    try f.controller.remote_wakeup(&f.device.interface);
    try expectEqual(.waking, f.device.bus_state);
    if (case == .waking) return;
    try f.run(3_000, 20);
    try expect(model.upstream_until != null and !model.enables.wakeup);
}

test "suspend, the host's resume, and a remote wakeup" {
    inline for (dispatches) |dispatch| {
        const S = struct {
            var f: Fixture(dispatch) = undefined;
        };
        const f = &S.f;
        suspends = 0;
        resumes = 0;
        try f.init();
        try f.enumerate();
        const itf = &f.device.interface;
        const earlier = resumes;
        try enter_bus_case(f, .suspended);
        try expect(f.controller.suspended());
        try expectEqual(earlier + 1, suspends);
        f.io().host.resume_bus(f.io());
        try f.run(1_100, 20);
        try expect(!f.controller.suspended());
        try expectEqual(suspends, resumes);
        try std.testing.expectError(error.NotSuspended, f.controller.remote_wakeup(itf));

        for (0..2) |_| {
            f.io().host.sends_frames = false;
            try f.run(3_500, 20);
            try expect(f.controller.suspended());
            f.io().host.answers_wakeup = true;
            try f.controller.remote_wakeup(itf);
            try std.testing.expectError(error.NotSuspended, itf.signal_resume());
            // 5 ms of silence, then the signal, then the host's frames.
            try f.run(12_000, 20);
            try expect(!f.controller.suspended());
            try expectEqual(.awake, f.device.bus_state);
        }
        // The host ignores one, and takes the next.
        f.io().host.sends_frames = false;
        f.io().host.answers_wakeup = false;
        try f.run(3_500, 20);
        try f.controller.remote_wakeup(itf);
        try f.run(20_000, 20);
        try expect(f.controller.suspended());
        try expectEqual(.suspended, f.device.bus_state);
        f.io().host.answers_wakeup = true;
        try f.controller.remote_wakeup(itf);
        try f.run(12_000, 20);
        try expect(!f.controller.suspended());
        try expectEqual(suspends, resumes);

        f.app = .echo;
        f.io().host.reads = true;
        try f.expect_echo("awake");
    }
}

test "flags of before the signal do not end a remote wakeup" {
    const S = struct {
        var f: Fixture(.foreground) = undefined;
    };
    const f = &S.f;
    try f.init();
    try f.enumerate();
    try enter_bus_case(f, .suspended);
    const model = f.io();
    // The host's last resume has set it.
    model.events.wakeup = true;
    try f.controller.remote_wakeup(&f.device.interface);
    model.events.suspended = true;
    try f.pass();
    try expect(model.enables.wakeup and !model.enables.suspended);
    try expectEqual(.waking, f.device.bus_state);

    // Silence after activity that was not a frame.
    try f.init();
    try f.enumerate();
    try enter_bus_case(f, .suspended);
    model.events.suspended = true;
    try f.controller.remote_wakeup(&f.device.interface);
    while (model.upstream_until == null) try f.step(20);
    try f.run(1_000, 20);
    try expect(model.upstream_until != null);
    try expectEqual(.waking, f.device.bus_state);
}

test "a remote wakeup is refused when the bus is not known to be silent" {
    const S = struct {
        var f: Fixture(.foreground) = undefined;
    };
    const f = &S.f;
    const itf = &f.device.interface;
    for ([_]enum { frame, reset, setup }{ .frame, .reset, .setup }) |event| {
        try f.init();
        try f.enumerate();
        try enter_bus_case(f, .suspended);
        const model = f.io();
        switch (event) {
            .frame => model.start_of_frame(),
            .reset => model.host.reset_bus(model),
            .setup => model.raise_endpoint(0, .{ .setup = true }),
        }
        try std.testing.expectError(error.NotSuspended, itf.signal_resume());
        try expect(!model.control.upstream_resume);
    }
    try f.init();
    try std.testing.expectError(error.NotSuspended, itf.signal_resume());
    f.device.stop();
    try std.testing.expectError(error.NotSuspended, itf.signal_resume());
}

test "each packet and reset of a suspended device is reported after the resume" {
    inline for (dispatches) |dispatch| {
        const S = struct {
            var f: Fixture(dispatch) = undefined;
        };
        const f = &S.f;
        for ([_]BusCase{ .suspended, .waking, .waking_after_signal }) |case| {
            for ([_]enum { setup, out, in, reset }{ .setup, .out, .in, .reset }) |event| {
                try f.init();
                try f.enumerate();
                f.io().host.reads = false;
                if (event == .in) try expectEqual(1, f.device.interface.ep_writev(.ep2, &.{"x"}));
                try enter_bus_case(f, case);
                const model = f.io();
                switch (event) {
                    .in => model.host.reads = true,
                    .setup => model.host.request(get_descriptor(1, 0, 18)),
                    .out => model.host.out = "abc",
                    .reset => model.host.reset_bus(model),
                }
                model.upstream_until = null;
                model.host.next_at = model.now;
                if (event == .reset) model.raise(.{ .suspended = true }) else model.advance(60_000);
                model.events.start_of_frame = false;
                try expect(f.controller.suspended());
                try f.pass();
                if (event != .reset) try expectEqual(.awake, f.device.bus_state);
                // A SUSPEND beside the reset may be newer. The next frame settles it.
                model.start_of_frame();
                try f.run(100, 5);
                try expect(!f.controller.suspended());
                try expectEqual(.awake, f.device.bus_state);
            }
        }
    }
}

test "a suspend and a resume at any point of a pass end in the state of the bus" {
    const Actions = struct {
        fn silence(model: *Model) void {
            model.host.sends_frames = false;
            model.raise(.{ .suspended = true });
            model.suspend_raised = true;
            model.idle_since = model.now;
        }
        fn frame(model: *Model) void {
            model.host.sends_frames = true;
            model.start_of_frame();
        }
        fn nothing(_: *Model) void {}
        /// The bus falls silent, and wakes again before the pass sees it.
        fn both(model: *Model) void {
            silence(model);
            frame(model);
        }
        /// A late pass finds the frame and the silence of 3 ms after it.
        fn both_reversed(model: *Model) void {
            frame(model);
            silence(model);
        }
    };
    inline for (dispatches) |dispatch| {
        const S = struct {
            var f: Fixture(dispatch) = undefined;
            var copy: Fixture(dispatch) = undefined;
        };
        const f = &S.f;
        for (std.enums.values(BusCase)) |case| {
            try f.init();
            try f.enumerate();
            try enter_bus_case(f, case);
            S.copy = f.*;
            const Function = *const fn (*Model) void;
            // What the pass begins with, then what happens inside it. It is far too short for a second silence.
            for ([_][2]Function{
                .{ Actions.nothing, Actions.silence },
                .{ Actions.nothing, Actions.frame },
                .{ Actions.nothing, Actions.both },
                .{ Actions.silence, Actions.frame },
                .{ Actions.frame, Actions.silence },
                .{ Actions.both_reversed, Actions.frame },
            }) |actions| {
                const before, const during = actions;
                var k: usize = 0;
                while (true) : (k += 1) {
                    f.* = S.copy;
                    const model = f.io();
                    errdefer std.debug.print("{t}, access {}\n", .{ case, k });
                    before(model);
                    model.action = .{ .at = model.accesses + k, .function = during };
                    try f.pass();
                    const finished = model.action != null and k != 0;
                    model.action = null;
                    const awake = model.host.sends_frames;
                    try f.run(if (awake) 1_100 else 200, 20);
                    try expectEqual(!awake, f.controller.suspended());
                    try expectEqual(!awake, f.device.bus_state != .awake);
                    // It goes on working.
                    model.host.sends_frames = true;
                    model.start_of_frame();
                    try f.run(1_100, 20);
                    try expect(!f.controller.suspended());
                    if (finished) break;
                }
            }
        }
    }
}

test "no flag or pair of flags enters the handler for ever, in any state" {
    const Flag = union(enum) { bus: driver.Events, endpoint: struct { u3, driver.EndpointEvents } };
    const flags = [_]Flag{
        .{ .bus = .{ .suspended = true } },
        .{ .bus = .{ .start_of_frame = true } },
        .{ .bus = .{ .reset = true } },
        .{ .bus = .{ .wakeup = true } },
        .{ .bus = .{ .ram_access = true } },
        .{ .endpoint = .{ 0, .{ .setup = true } } },
        .{ .endpoint = .{ 0, .{ .complete_out = true } } },
        .{ .endpoint = .{ 0, .{ .complete_in = true } } },
        .{ .endpoint = .{ 1, .{ .complete_out = true } } },
        .{ .endpoint = .{ 1, .{ .complete_in = true } } },
        .{ .endpoint = .{ 2, .{ .complete_in = true } } },
        .{ .endpoint = .{ 2, .{ .failed_in = true, .stalled_in = true } } },
    };
    const Lifetime = enum { live, unavailable, before_the_first_reset };
    const S = struct {
        var f: Fixture(.interrupt) = undefined;
        var copy: Fixture(.interrupt) = undefined;

        fn raise(model: *Model, flag: Flag) void {
            switch (flag) {
                .bus => |events| if (events.reset) model.host.reset_bus(model) else model.raise(events),
                .endpoint => |event| {
                    model.raise_endpoint(event[0], event[1]);
                    if (event[1].complete_out) model.status[event[0]].out_full = true;
                    if (event[1].complete_in) model.status[event[0]].in_ready = false;
                },
            }
        }
    };
    const f = &S.f;
    for (std.enums.values(BusCase)) |case| for (std.enums.values(Lifetime)) |lifetime| {
        try f.init();
        if (lifetime == .before_the_first_reset) {
            // After `stop` and `init` the old configuration stays revoked until the host resets the bus.
            if (case != .awake) continue;
            f.device.stop();
            try f.device.init();
        } else {
            try f.enumerate();
            try enter_bus_case(f, case);
        }
        S.copy = f.*;
        for (flags, 0..) |a, i| for (flags, 0..) |b, j| {
            f.* = S.copy;
            const model = f.io();
            errdefer std.debug.print("{t}, {t}, flags {} and {}\n", .{ case, lifetime, i, j });
            if (lifetime == .unavailable) {
                model.host.reset_bus(model);
                try expectEqual(0, f.device.interface.ep_writev(.ep2, &.{"x"}));
            }
            S.raise(model, a);
            S.raise(model, b);
            // `pass` fails if the interrupt is asserted afterwards without a new event.
            for (0..3) |_| try f.pass();
            try expect(!model.interrupt_asserted());
        };
    };
}

test "a pass at the next frame is asked for once each time" {
    const S = struct {
        var f: Fixture(.interrupt) = undefined;
    };
    const f = &S.f;
    try f.init();
    const model = f.io();
    try f.enumerate();
    try enter_bus_case(f, .awake);
    try f.run(3_000, 20);

    var passes = f.passes;
    try f.run(3_000, 20);
    try expectEqual(passes, f.passes);
    for (0..3) |_| {
        // Two calls ask for the same pass, and an old flag does not count.
        f.device.wake_at_next_frame();
        f.device.wake_at_next_frame();
        try expect(!model.interrupt_asserted());
        try f.run(3_000, 20);
        passes += 1;
        try expectEqual(passes, f.passes);
    }

    // The pass that reports the suspend takes the place of this one.
    f.device.wake_at_next_frame();
    model.host.sends_frames = false;
    model.frame_at = model.now + 1_000_000_000;
    try f.run(3_500, 20);
    try expectEqual(passes + 1, f.passes);
    try expectEqual(.suspended, f.device.bus_state);
    f.device.wake_at_next_frame();
    try expect(!model.interrupt_asserted());

    f.device.stop();
    const accesses = model.accesses;
    f.device.wake_at_next_frame();
    try expectEqual(accesses, model.accesses);
}

// Leaving

test "stop is visible to the host, and init attaches again" {
    inline for (dispatches) |dispatch| {
        const S = struct {
            var f: Fixture(dispatch) = undefined;
        };
        const f = &S.f;
        f.* = .{};
        f.device.stop();
        try expectEqual(0, f.io().accesses);
        try f.init();
        try f.enumerate();
        const start = f.io().now;
        f.device.stop();
        try expect(!f.io().is_attached() and !f.io().line_enabled);
        try expectEqual(0, f.io().holds);
        f.device.stop();
        try expect(f.io().now - start > 2_000_000);
        try expectEqual(.detached, f.device.interface.lifetime);
        try f.pass();
        try f.device.init();
        try f.enumerate();
        try f.expect_echo("again");
    }
}

test "leaving gives the host its last status, and ends in every state of the bus" {
    const S = struct {
        var f: Fixture(.foreground) = undefined;
        fn silence(model: *Model) void {
            model.host.sends_frames = false;
        }
    };
    const f = &S.f;
    const Case = enum { frames, no_frames, reset, suspended };
    for (std.enums.values(Case)) |case| {
        try f.init();
        try f.enumerate();
        const model = f.io();
        model.host.reads = false;
        model.host.request(set_dtr(false));
        f.wait_for_setup();
        try f.pass();
        // `detached` of the model forgets the transfer.
        switch (case) {
            .frames => {},
            .no_frames => {
                // Not silent, but nothing that counts.
                model.host.sends_frames = false;
                model.host.reads = true;
            },
            .reset => {
                model.host.wants_reset = true;
                // So the reset does not move it.
                model.frame = 0;
            },
            .suspended => model.action = .{ .at = model.accesses + 100, .function = S.silence },
        }
        model.finished_requests = 0;
        const start = model.now;
        f.device.leave(&f.controller);
        try f.check();
        try expect(!model.is_attached());
        const duration = model.now - start;
        switch (case) {
            .frames => try expect(duration > 9_000_000 and duration < 14_000_000),
            .no_frames => try expect(duration > 20_000_000 and duration < 24_000_000),
            .reset => try expect(duration < 5_000_000),
            .suspended => try expect(duration < 8_000_000),
        }
        if (case != .reset) try expectEqual(1, model.finished_requests);
    }
}
