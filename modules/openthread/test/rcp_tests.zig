const std = @import("std");
const ot = @import("openthread");
const sim = @import("sim.zig");
const Rcp = ot.Rcp;
const Transport = Rcp.Transport;
const expect = std.testing.expect;
const equal = std.testing.expectEqual;

const Script = struct {
    input: []const u8 = &.{},
    input_backend: ?struct {
        ptr: *anyopaque,
        receive: *const fn (*anyopaque, []u8) usize,
        abort: *const fn (*anyopaque) void,
    } = null,
    pending: ?[]const u8 = null,
    output: [4096]u8 = undefined,
    len: usize = 0,
    complete: bool = true,
    level: bool = false,
    /// The terminal session's identity: it changes at every DTR edge, as CDC's does.
    session_id: u32 = 0,
    generation: u32 = 0,
    aborts: usize = 0,
    bootloader: ?*const fn () void = null,

    fn drive(self: *Script, level: bool) void {
        if (self.level != level) self.session_id +%= 1;
        self.level = level;
    }

    fn cast(ptr: *anyopaque) *Script {
        return @ptrCast(@alignCast(ptr));
    }

    fn poll(_: *anyopaque) void {}

    fn send(ptr: *anyopaque, bytes: []const u8) void {
        const self = cast(ptr);
        std.debug.assert(self.pending == null);
        self.pending = bytes;
    }

    fn sent(ptr: *anyopaque) bool {
        const self = cast(ptr);
        if (!self.complete) return false;
        const bytes = self.pending orelse return false;
        @memcpy(self.output[self.len..][0..bytes.len], bytes);
        self.len += bytes.len;
        self.pending = null;
        return true;
    }

    fn abort(ptr: *anyopaque) void {
        const self = cast(ptr);
        self.pending = null;
        self.input = &.{};
        if (self.input_backend) |backend| backend.abort(backend.ptr);
        self.aborts += 1;
    }

    fn submit_through_escape(self: *Script) void {
        const chunk = self.pending orelse @panic("no submitted chunk");
        const end = (std.mem.lastIndexOfScalar(u8, chunk, 0x7d) orelse @panic("no escape")) + 1;
        @memcpy(self.output[self.len..][0..end], chunk[0..end]);
        self.len += end;
    }

    fn receive(ptr: *anyopaque, buffer: []u8) usize {
        const self = cast(ptr);
        if (self.input_backend) |backend| return backend.receive(backend.ptr, buffer);
        const count = @min(buffer.len, self.input.len);
        @memcpy(buffer[0..count], self.input[0..count]);
        self.input = self.input[count..];
        return count;
    }

    fn dtr(ptr: *anyopaque) bool {
        return cast(ptr).level;
    }

    fn terminal(ptr: *anyopaque) u32 {
        return cast(ptr).session_id;
    }

    fn session(ptr: *anyopaque) u32 {
        return cast(ptr).generation;
    }

    fn transport(self: *Script, always_open: bool) Transport {
        return .{
            .context = self,
            .vtable = &.{
                .poll = poll,
                .send = send,
                .sent = sent,
                .abort = abort,
                .receive = receive,
                .dtr = dtr,
                .terminal = terminal,
                .session = session,
            },
            .always_open = always_open,
        };
    }
};

fn entropy(output: []u8) error{EntropyUnavailable}!void {
    @memset(output, 42);
}

fn aes(key: *const [16]u8, input: *const [16]u8, output: *[16]u8) anyerror!void {
    std.crypto.core.aes.Aes128.initEnc(key.*).encrypt(output, input);
}

fn fatal(cause: ot.FatalCause) noreturn {
    std.debug.panic("RCP fatal: {t}", .{cause});
}

fn init(rcp: *Rcp, medium: *sim.Medium, script: *Script, uart: bool) !*sim.SimRadio {
    return init_after(.power_on, rcp, medium, script, uart);
}

fn init_after(reason: Rcp.ResetReason, rcp: *Rcp, medium: *sim.Medium, script: *Script, uart: bool) !*sim.SimRadio {
    const device = medium.add_radio(.{ .offset_us = 1000 });
    device.source_limit_per_kind = 16;
    try rcp.init(.{
        .transport = script.transport(uart),
        .entropy = entropy,
        .aes = aes,
        .eui64 = .{ 2, 0, 0, 0, 0, 0, 0, 1 },
        .reset_reason = reason,
        .fatal = fatal,
        .bootloader = script.bootloader,
        .radio = device.radio(),
        .sleep_after_receive = sim.SimRadio.sleep_after_receive,
        .transmit_with_poll_response = sim.SimRadio.transmit_with_poll_response,
        .receive_after_exchange = sim.SimRadio.receive_after_exchange,
        .receive_intent_channel = sim.SimRadio.receive_intent_channel,
        .recover_fault_receive = sim.SimRadio.recover_fault_receive,
        .is_quarantined = sim.SimRadio.is_quarantined,
        .clock = medium.add_radio(.{}).clock_device(),
    });
    return device;
}

fn update_crc(current: u16, byte: u8) u16 {
    var crc = current ^ byte;
    for (0..8) |_| crc = (crc >> 1) ^ (if (crc & 1 != 0) @as(u16, 0x8408) else 0);
    return crc;
}

fn append_byte(buffer: []u8, count: *usize, byte: u8) void {
    switch (byte) {
        0x7e, 0x7d, 0x11, 0x13, 0xf8 => {
            buffer[count.*] = 0x7d;
            count.* += 1;
            buffer[count.*] = byte ^ 0x20;
        },
        else => buffer[count.*] = byte,
    }
    count.* += 1;
}

fn encode(buffer: []u8, bytes: []const u8) []const u8 {
    buffer[0] = 0x7e;
    var len: usize = 1;
    var crc: u16 = 0xffff;
    for (bytes) |byte| {
        crc = update_crc(crc, byte);
        append_byte(buffer, &len, byte);
    }
    append_byte(buffer, &len, @truncate(~crc));
    append_byte(buffer, &len, @truncate(~crc >> 8));
    buffer[len] = 0x7e;
    return buffer[0 .. len + 1];
}

fn contains_frame(wire: []const u8, payload: []const u8) bool {
    var expected: [1024]u8 = undefined;
    return std.mem.indexOf(u8, wire, encode(&expected, payload)) != null;
}

fn count_frames(wire: []const u8, payload: []const u8) usize {
    var expected: [1024]u8 = undefined;
    return std.mem.count(u8, wire, encode(&expected, payload));
}

test "DTR settle accepts early stack RESET and holds its reply" {
    var medium = sim.Medium.init(std.testing.allocator, 1);
    defer medium.deinit();
    var script: Script = .{};
    var rcp: Rcp = undefined;
    const device = try init(&rcp, &medium, &script, false);
    defer rcp.deinit();
    script.drive(true);
    rcp.process();
    try equal(.settling, rcp.phase);
    medium.advance(1000);
    var encoded_command: [32]u8 = undefined;
    script.input = encode(&encoded_command, &.{ 0x81, 1, 2 });
    rcp.process();
    try equal(.disabled, device.radio().state());
    try equal(0, script.len);
    medium.advance(8999);
    rcp.process();
    try equal(0, script.len);
    medium.advance(1);
    rcp.process();
    rcp.process();
    rcp.process();
    try equal(.open, rcp.phase);
    var reader: WireReader = .{ .wire = script.output[0..script.len] };
    try std.testing.expectEqualSlices(u8, &reset_power_on, (try reader.next()).?);
    try equal(null, try reader.next());
}

test "drop and rise before process reset once, with reset notification on reopen" {
    var medium = sim.Medium.init(std.testing.allocator, 2);
    defer medium.deinit();
    var script: Script = .{};
    var rcp: Rcp = undefined;
    const device = try init(&rcp, &medium, &script, false);
    defer rcp.deinit();
    script.drive(true);
    rcp.process();
    medium.advance(10_000);
    rcp.process();
    var encoded_command: [32]u8 = undefined;
    script.input = encode(&encoded_command, &.{ 0x81, 3, 0x20, 1 });
    rcp.process();
    try expect(device.radio().state() != .disabled);
    script.len = 0;
    script.drive(false);
    script.drive(true);
    rcp.process();
    try equal(1, script.aborts);
    try equal(.settling, rcp.phase);
    try equal(.disabled, device.radio().state());
    try equal(0, script.len);
    medium.advance(10_000);
    rcp.process();
    try equal(.open, rcp.phase);
    try expect(contains_frame(script.output[0..script.len], &.{ 0x80, 6, 0, 114 }));
}

test "a terminal session that ends unseen while closed needs no second reset" {
    var medium = sim.Medium.init(std.testing.allocator, 2);
    defer medium.deinit();
    var script: Script = .{};
    var rcp: Rcp = undefined;
    _ = try init(&rcp, &medium, &script, false);
    defer rcp.deinit();
    // A host opens and closes before the first pass, and the next host opens.
    script.drive(true);
    script.drive(false);
    script.drive(true);
    rcp.process();
    try equal(0, script.aborts);
    try equal(.settling, rcp.phase);
    medium.advance(10_000);
    rcp.process();
    rcp.process();
    try equal(.open, rcp.phase);
    var reader: WireReader = .{ .wire = script.output[0..script.len] };
    try std.testing.expectEqualSlices(u8, &reset_power_on, (try reader.next()).?);
    try equal(null, try reader.next());

    // After a seen drop, an unseen open and close followed by a reopen resets only once.
    script.drive(false);
    rcp.process();
    try equal(1, script.aborts);
    try equal(.closed, rcp.phase);
    script.drive(true);
    script.drive(false);
    script.drive(true);
    rcp.process();
    try equal(1, script.aborts);
    try equal(.settling, rcp.phase);
}

test "boot status carries the chip's reset reason, and a stack RESET does not repeat it" {
    // SPINEL_STATUS_RESET_* from src/lib/spinel/spinel.h.
    const cases = [_]struct { Rcp.ResetReason, u8 }{
        .{ .power_on, 112 }, .{ .external, 113 }, .{ .software, 114 },
        .{ .fault, 115 },    .{ .crash, 116 },    .{ .assert, 117 },
        .{ .other, 118 },    .{ .unknown, 119 },  .{ .watchdog, 120 },
    };
    for (cases, 0..) |case, seed| {
        var medium = sim.Medium.init(std.testing.allocator, seed);
        defer medium.deinit();
        var script: Script = .{};
        var rcp: Rcp = undefined;
        _ = try init_after(case[0], &rcp, &medium, &script, true);
        defer rcp.deinit();
        rcp.process();
        rcp.process();
        try equal(1, count_frames(script.output[0..script.len], &.{ 0x80, 6, 0, case[1] }));
        script.len = 0;
        command(&rcp, &script, &stack_reset);
        rcp.process();
        try equal(1, count_frames(script.output[0..script.len], &reset_power_on));
        if (case[0] != .power_on)
            try equal(0, count_frames(script.output[0..script.len], &.{ 0x80, 6, 0, case[1] }));
    }
}

test "USB configuration and an early drop keep the chip's reset reason until a host opens the port" {
    var medium = sim.Medium.init(std.testing.allocator, 1);
    defer medium.deinit();
    var script: Script = .{};
    var rcp: Rcp = undefined;
    _ = try init_after(.watchdog, &rcp, &medium, &script, false);
    defer rcp.deinit();
    rcp.process();
    script.generation +%= 1;
    rcp.process();
    script.drive(true);
    rcp.process();
    script.drive(false);
    rcp.process();
    try equal(0, script.len);
    for ([_]u8{ 120, 114 }) |status| {
        script.len = 0;
        script.drive(true);
        rcp.process();
        medium.advance(10_000);
        rcp.process();
        var reader: WireReader = .{ .wire = script.output[0..script.len] };
        try std.testing.expectEqualSlices(u8, &.{ 0x80, 6, 0, status }, (try reader.next()).?);
        try equal(null, try reader.next());
        script.drive(false);
        rcp.process();
    }
}

test "the first host's RESET in the settle time is answered with the chip's reset reason" {
    var medium = sim.Medium.init(std.testing.allocator, 1);
    defer medium.deinit();
    var script: Script = .{};
    var rcp: Rcp = undefined;
    _ = try init_after(.watchdog, &rcp, &medium, &script, false);
    defer rcp.deinit();
    script.drive(true);
    rcp.process();
    command(&rcp, &script, &stack_reset);
    try equal(0, script.len);
    medium.advance(10_000);
    rcp.process();
    var reader: WireReader = .{ .wire = script.output[0..script.len] };
    try std.testing.expectEqualSlices(u8, &.{ 0x80, 6, 0, 120 }, (try reader.next()).?);
    try equal(null, try reader.next());
    script.len = 0;
    command(&rcp, &script, &stack_reset);
    try equal(1, count_frames(script.output[0..script.len], &reset_power_on));
}

// Spinel command, property and status values from src/lib/spinel/spinel.h.
const phy_enable = [_]u8{ 0x81, 3, 0x20, 1 };
const stack_reset = [_]u8{ 0x80, 1, 2 };
const platform_reset = [_]u8{ 0x80, 1, 1 };
const protocol_get = [_]u8{ 0x81, 2, 1 };
const protocol_reply = [_]u8{ 0x81, 6, 1, 4, 3 };
const reset_power_on = [_]u8{ 0x80, 6, 0, 112 };
const reset_software = [_]u8{ 0x80, 6, 0, 114 };
const data = [_]u8{ 0x61, 0x98, 9, 0x34, 0x12, 2, 0, 1, 0, 0x41 };
const poll_frame = [_]u8{ 0x63, 0x98, 9, 0x34, 0x12, 2, 0, 1, 0, 4 };
const secured = [_]u8{ 0x69, 0xa8, 9, 0x34, 0x12, 2, 0, 1, 0, 0x0d, 0, 0, 0, 0, 7, 11, 22, 33, 44, 55, 66, 0, 0, 0, 0 };
const channel = 15;

fn command(rcp: *Rcp, script: *Script, message: []const u8) void {
    var bytes: [512]u8 = undefined;
    script.input = encode(&bytes, message);
    rcp.process();
    rcp.process();
    rcp.process();
    std.debug.assert(script.input.len == 0);
}

fn start_usb(rcp: *Rcp, script: *Script, medium: *sim.Medium) void {
    script.drive(true);
    rcp.process();
    medium.advance(10_000);
    rcp.process();
}

fn set_address(rcp: *Rcp, script: *Script, addr: u8, rx: bool) void {
    command(rcp, script, &phy_enable);
    command(rcp, script, &.{ 0x81, 3, 0x21, channel });
    command(rcp, script, &.{ 0x81, 3, 0x36, 0x34, 0x12 });
    command(rcp, script, &.{ 0x81, 3, 0x35, addr, 0 });
    if (rx) command(rcp, script, &.{ 0x81, 3, 0x37, 1 });
}

fn queue_tx(rcp: *Rcp, script: *Script, comptime packet: anytype, retries: u8) void {
    queue_tx_with_tid(rcp, script, packet, channel, retries, 2);
}

fn queue_tx_with_tid(rcp: *Rcp, script: *Script, comptime packet: anytype, tx_channel: u8, retries: ?u8, tid: u4) void {
    var message = [_]u8{ 0x80 | @as(u8, tid), 3, 0x71, packet.len + 2, 0 } ++ packet.* ++
        [_]u8{ 0, 0, tx_channel, 0, 0, 0 };
    if (retries) |count| {
        message[message.len - 2] = count;
        command(rcp, script, &message);
    } else {
        // Stop after the channel to exercise Spinel's default retries and CSMA.
        command(rcp, script, message[0 .. message.len - 3]);
    }
}

fn schedule_window(rcp: *Rcp, script: *Script, now: u64) void {
    var message = [_]u8{ 0x81, 3, 0x3d } ++ @as([12]u8, @splat(0)) ++ [_]u8{channel};
    std.mem.writeInt(u64, message[3..11], now + 20_000, .little);
    std.mem.writeInt(u32, message[11..15], 15_000, .little);
    command(rcp, script, &message);
}

fn prepare_scan(rcp: *Rcp, script: *Script, duration: u8) void {
    command(rcp, script, &.{ 0x81, 3, 0x31, channel });
    command(rcp, script, &.{ 0x81, 3, 0x32, duration, 0 });
}

fn peer_radio(medium: *sim.Medium, address: u16) !sim.Radio {
    const peer = medium.add_radio(.{}).radio();
    try peer.enable();
    peer.set_short_address(address);
    peer.set_pan_id(0x1234);
    return peer;
}

fn install_keys(rcp: *Rcp, script: *Script) void {
    install_dataset_keys(rcp, script, .{ 1, 2, 3 });
}

fn install_dataset_keys(rcp: *Rcp, script: *Script, keys: [3]u8) void {
    const key_message = [_]u8{ 0x81, 3, 0x80, 0x10, 1, 7 } ++
        [_]u8{ 16, 0 } ++ @as([16]u8, @splat(keys[0])) ++
        [_]u8{ 16, 0 } ++ @as([16]u8, @splat(keys[1])) ++
        [_]u8{ 16, 0 } ++ @as([16]u8, @splat(keys[2]));
    command(rcp, script, &key_message);
}

test "returning to a recent dataset restores its MAC counter floor" {
    for ([_][3]u8{ .{ 1, 2, 3 }, .{ 2, 2, 2 } }) |dataset| {
        var medium = sim.Medium.init(std.testing.allocator, 23);
        defer medium.deinit();
        var script: Script = .{};
        var rcp: Rcp = undefined;
        _ = try init(&rcp, &medium, &script, true);
        defer rcp.deinit();
        set_address(&rcp, &script, 1, false);
        set_counter(&rcp, &script, 70);
        install_dataset_keys(&rcp, &script, dataset);
        for (0..2) |i| {
            queue_tx(&rcp, &script, &secured, 0);
            medium.advance(2400);
            rcp.process();
            try equal(70 + i, medium.frames()[i].security.?.counter);
        }

        set_counter(&rcp, &script, 0);
        install_dataset_keys(&rcp, &script, .{ 10, 11, 12 });
        queue_tx(&rcp, &script, &secured, 0);
        medium.advance(2400);
        rcp.process();
        try equal(0, medium.frames()[2].security.?.counter);

        install_dataset_keys(&rcp, &script, dataset);
        queue_tx(&rcp, &script, &secured, 0);
        medium.advance(2400);
        rcp.process();
        try equal(327, medium.frames()[3].security.?.counter);
        try medium.audit_security(.{});
    }
}

fn set_counter(rcp: *Rcp, script: *Script, counter: u32) void {
    var message = [_]u8{ 0x81, 3, 0x81, 0x10, 0, 0, 0, 0 };
    std.mem.writeInt(u32, message[4..8], counter, .little);
    command(rcp, script, &message);
}

fn spent_counter(medium: *const sim.Medium) !u32 {
    for (medium.frames()) |air| if (air.security) |security| return security.counter;
    return error.NoSecuredTransmission;
}

test "stack reset and DTR drops quiesce the radio in every operation" {
    const Work = enum { tx, retry, scan, receive_at, poll_response };
    const Trigger = enum { dtr_drop, cdc_reset, uart_reset };
    for ([_]Trigger{ .dtr_drop, .cdc_reset, .uart_reset }) |trigger| {
        const uart = trigger == .uart_reset;
        for ([_]Work{ .tx, .retry, .scan, .receive_at, .poll_response }) |work| {
            var medium = sim.Medium.init(std.testing.allocator, 4);
            defer medium.deinit();
            var script: Script = .{};
            var rcp: Rcp = undefined;
            const device = try init(&rcp, &medium, &script, uart);
            defer rcp.deinit();
            if (!uart) start_usb(&rcp, &script, &medium);
            set_address(&rcp, &script, 1, false);

            switch (work) {
                .tx, .retry => {
                    install_keys(&rcp, &script);
                    set_counter(&rcp, &script, 70);
                    queue_tx(&rcp, &script, &secured, 0);
                    medium.advance(2400);
                    rcp.process();
                    queue_tx(&rcp, &script, &secured, 2);
                    try equal(.transmit, device.radio().state());
                    // Complete the first attempt without an ACK. For retry,
                    // process the report, letting SubMac launch the next attempt.
                    medium.advance(if (work == .tx) 200 else 2400);
                    if (work == .retry) {
                        rcp.process();
                        try equal(.transmit, device.radio().state());
                    }
                    try equal(70, try spent_counter(&medium));
                },
                .scan => {
                    command(&rcp, &script, &.{ 0x81, 3, 0x31, channel });
                    command(&rcp, &script, &.{ 0x81, 3, 0x32, 20, 0 });
                    command(&rcp, &script, &.{ 0x81, 3, 0x30, 2 });
                    try equal(.energy_scan, device.radio().state());
                },
                .receive_at => {
                    schedule_window(&rcp, &script, device.radio().now_us());
                    try expect(device.next_window != null);
                },
                .poll_response => {
                    command(&rcp, &script, &.{ 0x81, 3, 0x3b, 0 });
                    const peer = try peer_radio(&medium, 2);
                    try peer.receive(channel);
                    queue_tx(&rcp, &script, &poll_frame, 0);
                    medium.advance(1600);
                    try expect(device.response != null);
                },
            }

            script.len = 0;
            if (trigger != .dtr_drop) {
                command(&rcp, &script, &stack_reset);
                try equal(.open, rcp.phase);
                try expect(contains_frame(script.output[0..script.len], &reset_power_on));
                try equal(1, script.aborts);
            } else {
                script.drive(false);
                rcp.process();
                try equal(.closed, rcp.phase);
                try equal(1, script.aborts);
                try equal(0, script.len);
            }
            try equal(.disabled, device.radio().state());
            try equal(null, device.next_window);
            try equal(null, device.response);
            const air_count = medium.frames().len;
            medium.advance(50_000);
            rcp.process();
            try equal(air_count, medium.frames().len);
            if (work == .tx or work == .retry) {
                if (trigger == .dtr_drop) start_usb(&rcp, &script, &medium);
                set_address(&rcp, &script, 1, false);
                if (work == .tx) set_counter(&rcp, &script, 0);
                install_keys(&rcp, &script);
                set_counter(&rcp, &script, if (work == .tx) 70 else 1070);
                queue_tx(&rcp, &script, &secured, 0);
                medium.advance(2400);
                rcp.process();
                try equal(if (work == .tx) @as(u32, 327) else 1070, medium.frames()[air_count].security.?.counter);
                try medium.audit_security(.{});
            }
        }
    }
}

test "open CDC survives suspend without losing a partially delivered command" {
    var medium = sim.Medium.init(std.testing.allocator, 5);
    defer medium.deinit();
    var script: Script = .{};
    var rcp: Rcp = undefined;
    _ = try init(&rcp, &medium, &script, false);
    defer rcp.deinit();
    start_usb(&rcp, &script, &medium);

    var buffer: [32]u8 = undefined;
    const wire = encode(&buffer, &protocol_get);
    script.input = wire[0..3];
    rcp.process();
    medium.advance(100_000);
    rcp.process();
    try equal(.open, rcp.phase);
    script.input = wire[3..];
    rcp.process();
    rcp.process();
    try equal(0, script.aborts);
    try expect(contains_frame(script.output[0..script.len], &protocol_reply));
}

test "platform RESET aborts the unsent tail before radio callbacks and later commands" {
    var medium = sim.Medium.init(std.testing.allocator, 6);
    defer medium.deinit();
    var script: Script = .{};
    var rcp: Rcp = undefined;
    const device = try init(&rcp, &medium, &script, false);
    defer rcp.deinit();
    start_usb(&rcp, &script, &medium);
    set_address(&rcp, &script, 2, true);

    script.complete = false;
    const peer = try peer_radio(&medium, 1);
    var escaped = data;
    escaped[escaped.len - 1] = 0x7e;
    try peer.transmit(&.{ .bytes = &escaped, .channel = channel, .csma_ca = false });
    medium.advance(1600);
    rcp.process();
    script.submit_through_escape();
    while (peer.poll() != null) {}
    try peer.transmit(&.{ .bytes = &data, .channel = channel, .csma_ca = false });
    medium.advance(1600);
    var wire: [64]u8 = undefined;
    const reset = encode(&wire, &platform_reset);
    const following = encode(wire[reset.len..], &phy_enable);
    script.input = wire[0 .. reset.len + following.len];
    rcp.process();
    try equal(1, script.aborts);
    try equal(.open, rcp.phase);
    try equal(.disabled, device.radio().state());
    script.complete = true;
    command(&rcp, &script, &.{ 0x83, 2, 1 });
    try expect_after_fragment(script.output[0..script.len], &.{ &reset_software, &.{ 0x83, 6, 1, 4, 3 } });
}

const DecodeHandler = *const fn (*anyopaque, ot.c.otError, [*]const u8, u16) callconv(.c) void;
extern fn microzig_test_decode_hdlc([*]const u8, u16, DecodeHandler, *anyopaque) void;

fn expect_after_fragment(wire: []const u8, replies: []const []const u8) !void {
    const Transcript = struct {
        expected: []const []const u8,
        broken: usize = 0,
        received: usize = 0,
        unexpected: bool = false,

        fn frame(ptr: *anyopaque, result: ot.c.otError, bytes: [*]const u8, len: u16) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (result != ot.c.OT_ERROR_NONE) {
                self.broken += 1;
            } else if (self.broken != 0) {
                if (self.received >= self.expected.len or
                    !std.mem.eql(u8, bytes[0..len], self.expected[self.received]))
                    self.unexpected = true;
                self.received += 1;
            }
        }
    };
    var transcript: Transcript = .{ .expected = replies };
    microzig_test_decode_hdlc(wire.ptr, @intCast(wire.len), Transcript.frame, &transcript);
    try equal(1, transcript.broken);
    try equal(replies.len, transcript.received);
    try expect(!transcript.unexpected);
}

test "timestamp property uses the offset clock of received radio frames" {
    var medium = sim.Medium.init(std.testing.allocator, 7);
    defer medium.deinit();
    var script: Script = .{};
    var rcp: Rcp = undefined;
    const device = try init(&rcp, &medium, &script, true);
    defer rcp.deinit();
    set_address(&rcp, &script, 2, true);
    const peer = try peer_radio(&medium, 1);
    try peer.transmit(&.{ .bytes = &data, .channel = channel, .csma_ca = false });
    medium.advance(1600);
    rcp.process();
    rcp.process();
    const before = try rx_timestamp(script.output[0..script.len]);
    script.len = 0;

    command(&rcp, &script, &.{ 0x81, 2, 0x82, 0x10 });
    var expected = [_]u8{ 0x81, 6, 0x82, 0x10, 0, 0, 0, 0, 0, 0, 0, 0 };
    const now = device.radio().now_us();
    std.mem.writeInt(u64, expected[4..12], now, .little);
    try expect(contains_frame(script.output[0..script.len], &expected));
    try expect(now != rcp.owner.now_us());

    script.len = 0;
    while (peer.poll() != null) {}
    try peer.transmit(&.{ .bytes = &data, .channel = channel, .csma_ca = false });
    medium.advance(1600);
    rcp.process();
    rcp.process();
    const after = try rx_timestamp(script.output[0..script.len]);
    try expect(before < now and now < after);
}

const WireReader = struct {
    wire: []const u8,
    buffer: [1024]u8 = undefined,

    fn next(self: *WireReader) !?[]const u8 {
        var len: usize = 0;
        var escaped = false;
        var crc: u16 = 0xffff;
        for (self.wire, 0..) |byte, i| {
            if (byte == 0x7e and len != 0) {
                if (crc != 0xf0b8 or len < 2 or escaped) return error.MalformedHdlc;
                self.wire = self.wire[i + 1 ..];
                return self.buffer[0 .. len - 2];
            }
            if (byte == 0x7e) continue;
            if (byte == 0x7d and !escaped) {
                escaped = true;
                continue;
            }
            const decoded = byte ^ (if (escaped) @as(u8, 0x20) else 0);
            escaped = false;
            if (len == self.buffer.len) return error.FrameTooLarge;
            self.buffer[len] = decoded;
            len += 1;
            crc = update_crc(crc, decoded);
        }
        if (len != 0 or escaped) return error.TruncatedHdlc;
        self.wire = &.{};
        return null;
    }
};

fn rx_timestamp(wire: []const u8) !u64 {
    var reader: WireReader = .{ .wire = wire };
    while (try reader.next()) |frame| {
        if (frame.len < 5 or !std.mem.eql(u8, frame[0..3], &.{ 0x80, 6, 0x71 })) continue;
        const length = std.mem.readInt(u16, frame[3..5], .little);
        // STREAM_RAW metadata is RSSI, noise, flags, then a length-prefixed
        // PHY struct beginning with channel, LQI and timestamp.
        const start = 5 + @as(usize, length) + 8;
        if (frame.len < start + 8) return error.ShortRadioMetadata;
        return std.mem.readInt(u64, frame[start..][0..8], .little);
    }
    return error.NoReceivedRadioFrame;
}

test "log flood leaves each command response whole and takes only one in-flight chunk" {
    var medium = sim.Medium.init(std.testing.allocator, 8);
    defer medium.deinit();
    var script: Script = .{};
    var rcp: Rcp = undefined;
    _ = try init(&rcp, &medium, &script, true);
    defer rcp.deinit();
    try equal(null, script.pending);
    rcp.process();
    try expect(contains_frame(script.output[0..script.len], &reset_power_on));
    try equal(null, script.pending);
    script.len = 0;
    script.complete = false;
    command(&rcp, &script, &protocol_get);
    const pending = script.pending orelse return error.NoPendingResponse;
    try expect(contains_frame(pending, &protocol_reply));
    command(&rcp, &script, &.{ 0x82, 2, 1 });
    for (0..32) |_| {
        rcp.log(ot.c.OT_LOG_LEVEL_WARN, "test warning");
        rcp.process();
    }
    try equal(0, script.len);
    try equal(8, rcp.log_count);
    script.complete = true;
    for (0..12) |_| rcp.process();
    var reader: WireReader = .{ .wire = script.output[0..script.len] };
    try std.testing.expectEqualSlices(u8, &protocol_reply, (try reader.next()).?);
    try std.testing.expectEqualSlices(u8, &.{ 0x82, 6, 1, 4, 3 }, (try reader.next()).?);
    var logs: usize = 0;
    while (try reader.next()) |frame| : (logs += 1) {
        try expect(std.mem.startsWith(u8, frame, &.{ 0x80, 6, 0x74 }));
    }
    try equal(8, logs);
}

test "faulting source match inserts still report exhausted short and extended tables" {
    for ([_]u8{ 0x84, 0x85 }) |property| {
        for ([_]bool{ false, true }) |fault_in_add| {
            var medium = sim.Medium.init(std.testing.allocator, 9);
            defer medium.deinit();
            var script: Script = .{};
            var rcp: Rcp = undefined;
            const device = try init(&rcp, &medium, &script, true);
            defer rcp.deinit();
            set_address(&rcp, &script, 2, true);
            command(&rcp, &script, &.{ 0x81, 3, 0x83, 0x26, 1 });
            var request = [_]u8{ 0x81, 4, property, 0x26 } ++ @as([8]u8, @splat(0));
            const size: usize = if (property == 0x84) 6 else 12;
            for (0..16) |i| {
                request[4] = @intCast(i + 10);
                command(&rcp, &script, request[0..size]);
            }
            request[4] = 26;
            if (fault_in_add) device.fault_on_source_add = true else device.inject_fault(.unexpected_disabled);
            script.len = 0;
            command(&rcp, &script, request[0..size]);
            try expect(contains_frame(script.output[0..script.len], &.{ 0x81, 6, 0, 11 }));
            try expect(device.match_enabled);
            try equal(@as(usize, 16), rcp.adapter.shadow.sources.items.len);
        }
    }
}

test "USB fault recovery keeps a streaming retune followed by an idle RX enable" {
    var medium = sim.Medium.init(std.testing.allocator, 9);
    defer medium.deinit();
    var script: Script = .{};
    var rcp: Rcp = undefined;
    const device = try init(&rcp, &medium, &script, false);
    defer rcp.deinit();
    start_usb(&rcp, &script, &medium);
    set_address(&rcp, &script, 2, true);
    command(&rcp, &script, &.{ 0x81, 3, 0x3b, 0 });
    command(&rcp, &script, &.{ 0x81, 3, 0x37, 1 });
    try equal(@as(?u8, channel), device.tuned_channel());
    device.inject_fault(.unexpected_disabled);
    script.len = 0;
    retune_and_enable_idle_rx(&rcp, &script);
    try equal(@as(?u8, channel + 1), device.tuned_channel());
    try expect(device.idle_rx);
    try expect(contains_frame(script.output[0..script.len], &.{ 0x82, 6, 0x21, channel + 1 }));
    try expect(contains_frame(script.output[0..script.len], &.{ 0x83, 6, 0, 0 }));
}

fn retune_and_enable_idle_rx(rcp: *Rcp, script: *Script) void {
    var input: [64]u8 = undefined;
    const first = encode(&input, &.{ 0x82, 3, 0x21, channel + 1 });
    const second = encode(input[first.len..], &.{ 0x83, 3, 0x3b, 1 });
    script.input = input[0 .. first.len + second.len];
    rcp.process();
    std.debug.assert(script.input.len == 0);
    rcp.process();
    rcp.process();
}

test "seventeenth short source match fails and disabling matching sets frame pending" {
    var medium = sim.Medium.init(std.testing.allocator, 9);
    defer medium.deinit();
    var script: Script = .{};
    var rcp: Rcp = undefined;
    _ = try init(&rcp, &medium, &script, true);
    defer rcp.deinit();
    set_address(&rcp, &script, 2, true);
    command(&rcp, &script, &.{ 0x81, 3, 0x83, 0x26, 1 });
    for (0..17) |i| {
        script.len = 0;
        command(&rcp, &script, &.{ 0x81, 4, 0x84, 0x26, @intCast(i + 10), 0 });
        const response: []const u8 = if (i == 16)
            &.{ 0x81, 6, 0, 11 }
        else
            &.{ 0x81, 7, 0x84, 0x26, @intCast(i + 10), 0 };
        try expect(contains_frame(script.output[0..script.len], response));
    }
    command(&rcp, &script, &.{ 0x81, 3, 0x83, 0x26, 0 });
    const peer = try peer_radio(&medium, 1);
    try peer.transmit(&.{ .bytes = &poll_frame, .channel = channel, .csma_ca = false });
    medium.advance(3000);
    rcp.process();
    const ack = medium.frames()[1];
    try expect(ack.automatic_ack);
    try expect(ack.bytes()[0] & 0x10 != 0);
}

test "Spinel configures and clears a peer's enhanced ACK metrics" {
    var medium = sim.Medium.init(std.testing.allocator, 10);
    defer medium.deinit();
    var script: Script = .{};
    var rcp: Rcp = undefined;
    _ = try init(&rcp, &medium, &script, true);
    defer rcp.deinit();
    set_address(&rcp, &script, 2, true);
    const peer = try peer_radio(&medium, 1);
    var enhanced = data;
    enhanced[1] = 0xa8;
    for ([_]u8{ 0x02, 0 }) |metrics| {
        command(&rcp, &script, &.{ 0x81, 3, 0x83, 0x10, 1, 0, 0, 0, 0, 0, 0, 0, 0, 1, metrics });
        try peer.transmit(&.{ .bytes = &enhanced, .channel = channel, .csma_ca = false });
        medium.advance(3000);
        rcp.process();
        const ack = medium.frames()[medium.frames().len - 1];
        try expect(ack.automatic_ack);
        const parsed = try @import("microzig").drivers.ieee802154.frame.parse(ack.bytes());
        try equal(metrics != 0, std.mem.indexOf(u8, parsed.header_ies, &.{ 0x9b, 0xb8, 0xea, 0 }) != null);
        while (peer.poll() != null) {}
    }
}

test "HDLC accepts every split and resynchronizes after damaged frames" {
    var medium = sim.Medium.init(std.testing.allocator, 11);
    defer medium.deinit();
    var script: Script = .{};
    var rcp: Rcp = undefined;
    _ = try init(&rcp, &medium, &script, true);
    defer rcp.deinit();
    rcp.process();
    var all_bytes: [259]u8 = undefined;
    all_bytes[0..3].* = .{ 0x81, 2, 1 };
    for (all_bytes[3..], 0..) |*byte, i| byte.* = @intCast(i);
    var encoded: [1024]u8 = undefined;
    const wire = encode(&encoded, &all_bytes);
    for (0..wire.len + 1) |offset| {
        script.len = 0;
        script.input = wire[0..offset];
        while (script.input.len != 0) rcp.process();
        script.input = wire[offset..];
        while (script.input.len != 0) rcp.process();
        rcp.process();
        rcp.process();
        try expect(contains_frame(script.output[0..script.len], &protocol_reply));
    }
    var short: [32]u8 = undefined;
    const good = encode(&short, &protocol_get);
    var bad: [32]u8 = undefined;
    @memcpy(bad[0..good.len], good);
    bad[2] ^= 1;
    script.len = 0;
    script.input = bad[0..good.len];
    rcp.process();
    script.input = good[0 .. good.len - 2];
    rcp.process();
    command(&rcp, &script, &protocol_get);
    try expect(contains_frame(script.output[0..script.len], &protocol_reply));
}

test "a log from a radio platform callback waits for the complete property response" {
    const Callback = struct {
        fn log(context: ?*anyopaque) void {
            const rcp: *Rcp = @ptrCast(@alignCast(context.?));
            rcp.log(ot.c.OT_LOG_LEVEL_WARN, "clock callback");
        }
    };
    var medium = sim.Medium.init(std.testing.allocator, 12);
    defer medium.deinit();
    var script: Script = .{};
    var rcp: Rcp = undefined;
    const device = try init(&rcp, &medium, &script, true);
    defer rcp.deinit();
    rcp.process();
    rcp.process();
    script.len = 0;
    device.on_clock_accuracy = .{ .context = &rcp, .call = Callback.log };
    command(&rcp, &script, &.{ 0x81, 2, 0x84, 0x10 });
    rcp.process();

    var reader: WireReader = .{ .wire = script.output[0..script.len] };
    try std.testing.expectEqualSlices(u8, &.{ 0x81, 6, 0x84, 0x10, 0 }, (try reader.next()).?);
    try expect(std.mem.startsWith(u8, (try reader.next()).?, &.{ 0x80, 6, 0x74 }));
    try equal(null, try reader.next());
}

test "the CSL uncertainty property adds the radio's launch lateness" {
    var medium = sim.Medium.init(std.testing.allocator, 12);
    defer medium.deinit();
    var script: Script = .{};
    var rcp: Rcp = undefined;
    const device = try init(&rcp, &medium, &script, true);
    defer rcp.deinit();
    rcp.process();
    rcp.process();
    // SPINEL_PROP_RCP_CSL_UNCERTAINTY, 0x805: the simulated SFD error is zero,
    // so the value is the lateness rounded up to 10 us units.
    const get_uncertainty = [_]u8{ 0x81, 2, 0x85, 0x10 };
    for ([_]struct { lateness_us: u16, units: u8 }{
        .{ .lateness_us = 0, .units = 0 },
        .{ .lateness_us = 3, .units = 1 },
        .{ .lateness_us = 25, .units = 3 },
    }) |case| {
        device.tx_at_lateness_us = case.lateness_us;
        script.len = 0;
        command(&rcp, &script, &get_uncertainty);
        rcp.process();
        var reader: WireReader = .{ .wire = script.output[0..script.len] };
        try std.testing.expectEqualSlices(u8, &.{ 0x81, 6, 0x85, 0x10, case.units }, (try reader.next()).?);
    }
}

test "raw sleep defers through admitted work and PHY disable cancels it" {
    const Work = enum { staged, active, retry, staged_scan, scan };
    for ([_]bool{ false, true }) |disable| {
        for ([_]Work{ .staged, .active, .retry, .staged_scan, .scan }) |work| {
            var medium = sim.Medium.init(std.testing.allocator, 13);
            defer medium.deinit();
            var script: Script = .{};
            var rcp: Rcp = undefined;
            const device = try init(&rcp, &medium, &script, true);
            defer rcp.deinit();
            set_address(&rcp, &script, 1, true);
            switch (work) {
                .staged => {
                    device.hold_tx_admission = true;
                    queue_tx(&rcp, &script, &data, 0);
                    // The busy returns keep the request staged across the passes.
                    try equal(0, medium.frames().len);
                },
                .active => {
                    queue_tx(&rcp, &script, &data, 0);
                    try equal(.transmit, device.radio().state());
                },
                .retry => {
                    queue_tx(&rcp, &script, &data, 1);
                    medium.advance(2400);
                    rcp.process();
                    try equal(1, medium.frames().len);
                    try equal(.transmit, device.radio().state());
                },
                .staged_scan, .scan => {
                    device.hold_scan_admission = work == .staged_scan;
                    command(&rcp, &script, &.{ 0x81, 3, 0x31, channel });
                    command(&rcp, &script, &.{ 0x81, 3, 0x32, 20, 0 });
                    command(&rcp, &script, &.{ 0x81, 3, 0x30, 2 });
                    try equal(@as(sim.Radio.State, if (work == .staged_scan) .receive else .energy_scan), device.radio().state());
                },
            }

            if (disable) {
                command(&rcp, &script, &.{ 0x81, 3, 0x20, 0 });
                try equal(.disabled, device.radio().state());
                queue_tx(&rcp, &script, &poll_frame, 0);
                const count = medium.frames().len;
                device.hold_tx_admission = false;
                device.hold_scan_admission = false;
                medium.advance(30_000);
                rcp.process();
                try equal(count, medium.frames().len);
                command(&rcp, &script, &phy_enable);
            } else {
                command(&rcp, &script, &.{ 0x81, 3, 0x37, 0 });
                try expect(contains_frame(script.output[0..script.len], &.{ 0x81, 6, 0x37, 0 }));
                // Attempt to overwrite the outstanding TX buffer before releasing it.
                queue_tx_with_tid(&rcp, &script, &poll_frame, channel, 0, 3);
                try expect(contains_frame(script.output[0..script.len], &.{ 0x83, 6, 0, 11 }));
                device.hold_tx_admission = false;
                device.hold_scan_admission = false;
                rcp.process();
                medium.advance(30_000);
                rcp.process();
                try equal(.sleep, device.radio().state());
                for (medium.frames()) |air| try std.testing.expectEqualSlices(u8, &data, air.bytes());
            }
            const count = medium.frames().len;
            queue_tx(&rcp, &script, &data, 0);
            medium.advance(3000);
            rcp.process();
            try equal(count + 1, medium.frames().len);
        }
    }
}

test "raw sleep preserves the STREAM_RAW transaction and quiets no-ACK retry backoff" {
    const Action = enum { sleep_before, sleep_during, disable_during, turn_idle_rx_on };
    for ([_]Action{ .sleep_before, .sleep_during, .disable_during, .turn_idle_rx_on }) |action| {
        var medium = sim.Medium.init(std.testing.allocator, 24);
        defer medium.deinit();
        var script: Script = .{};
        var rcp: Rcp = undefined;
        const device = try init(&rcp, &medium, &script, true);
        defer rcp.deinit();
        set_address(&rcp, &script, 1, true);
        if (action == .turn_idle_rx_on) command(&rcp, &script, &.{ 0x81, 3, 0x3b, 0 });
        queue_tx(&rcp, &script, &data, 6);
        try equal(.transmit, device.radio().state());
        const sleep = &[_]u8{ 0x81, 3, 0x37, 0 };
        if (action == .sleep_before) command(&rcp, &script, sleep);

        // The first retry has a zero exponent in OpenThread. Later retries
        // can wait on the software timer with no TX pending in the driver.
        for (0..6) |_| {
            medium.advance(2400);
            rcp.process();
            if (device.radio().state() != .transmit) break;
        }
        try expect(rcp.owner.alarms[1] != null);
        try expect(device.tx == null);
        switch (action) {
            .sleep_before => {},
            .sleep_during => command(&rcp, &script, sleep),
            .disable_during => command(&rcp, &script, &.{ 0x81, 3, 0x20, 0 }),
            .turn_idle_rx_on => command(&rcp, &script, &.{ 0x81, 3, 0x3b, 1 }),
        }
        if (action == .disable_during) {
            const count = medium.frames().len;
            try equal(.disabled, device.radio().state());
            medium.advance(30_000);
            rcp.process();
            try equal(count, medium.frames().len);
            continue;
        }
        if (action != .turn_idle_rx_on) try equal(.sleep, device.radio().state());
        const count = medium.frames().len;
        queue_tx_with_tid(&rcp, &script, &poll_frame, channel, 0, 3);
        try expect(contains_frame(script.output[0..script.len], &.{ 0x83, 6, 0, 11 }));
        try equal(count, medium.frames().len);

        for (0..16) |_| {
            medium.advance(30_000);
            rcp.process();
        }
        try equal(7, medium.frames().len);
        for (medium.frames()) |air| try std.testing.expectEqualSlices(u8, &data, air.bytes());
        try expect(contains_frame(script.output[0..script.len], &.{ 0x82, 6, 0, 17, 0, 0 }));
        try equal(@as(sim.Radio.State, if (action == .turn_idle_rx_on) .receive else .sleep), device.radio().state());
    }
}

test "raw sleep retires a one-shot with RX-on-when-idle false" {
    var medium = sim.Medium.init(std.testing.allocator, 25);
    defer medium.deinit();
    var script: Script = .{};
    var rcp: Rcp = undefined;
    const device = try init(&rcp, &medium, &script, true);
    defer rcp.deinit();
    set_address(&rcp, &script, 2, false);
    command(&rcp, &script, &.{ 0x81, 3, 0x3b, 0 });
    command(&rcp, &script, &.{ 0x81, 3, 0x37, 1 });
    try expect(device.receive_request != null);
    try expect(!device.idle_rx);
    command(&rcp, &script, &.{ 0x81, 3, 0x37, 0 });
    try equal(.sleep, device.radio().state());
    script.len = 0;
    const peer = try peer_radio(&medium, 1);
    try peer.transmit(&.{ .bytes = &data, .channel = channel, .csma_ca = false, .max_frame_retries = 0 });
    medium.advance(2400);
    rcp.process();
    rcp.process();
    try equal(1, medium.frames().len);
    try equal(0, script.len);
}

test "Spinel schedules receive through a transmit or scan without admitting competing work" {
    const Phase = enum { disabled, staged_tx, tx, staged_scan, scan };
    for ([_]Phase{ .disabled, .staged_tx, .tx, .staged_scan, .scan }) |phase| {
        var medium = sim.Medium.init(std.testing.allocator, 28);
        defer medium.deinit();
        var script: Script = .{};
        var rcp: Rcp = undefined;
        const device = try init(&rcp, &medium, &script, true);
        defer rcp.deinit();
        const scan = &[_]u8{ 0x84, 3, 0x30, 2 };
        const receive = &[_]u8{ 0x85, 3, 0x37, 1 };
        if (phase != .disabled) {
            set_address(&rcp, &script, 1, false);
            command(&rcp, &script, &.{ 0x81, 3, 0x3b, 0 });
            prepare_scan(&rcp, &script, 3);
            device.hold_tx_admission = phase == .staged_tx;
            device.hold_scan_admission = phase == .staged_scan;
            switch (phase) {
                .staged_tx, .tx => queue_tx(&rcp, &script, &data, 0),
                .staged_scan, .scan => command(&rcp, &script, &.{ 0x81, 3, 0x30, 2 }),
                .disabled => unreachable,
            }
        }
        try equal(@as(sim.Radio.State, switch (phase) {
            .disabled => .disabled,
            .staged_tx, .staged_scan => .sleep,
            .tx => .transmit,
            .scan => .energy_scan,
        }), device.radio().state());

        script.len = 0;
        command(&rcp, &script, scan);
        command(&rcp, &script, receive);
        try expect(contains_frame(script.output[0..script.len], &.{ 0x84, 6, 0, 4 }));
        try expect(contains_frame(script.output[0..script.len], if (phase == .disabled)
            &.{ 0x85, 6, 0x37, 1 }
        else
            &.{ 0x85, 6, 0, 4 }));
        schedule_window(&rcp, &script, device.radio().now_us());
        if (phase == .disabled) {
            try expect(contains_frame(script.output[0..script.len], &.{ 0x81, 6, 0, 4 }));
            try equal(null, device.next_window);
            continue;
        }
        try expect(device.next_window != null);
        device.hold_tx_admission = false;
        device.hold_scan_admission = false;
        rcp.process();
        medium.advance(6000);
        rcp.process();
        if (phase == .scan or phase == .staged_scan) {
            // NcpBase asks LinkRaw to receive after a scan, even with idle RX off.
            try expect(device.receive_request != null);
            command(&rcp, &script, &.{ 0x81, 3, 0x37, 0 });
        }
        try equal(.sleep, device.radio().state());
        medium.advance(15_000);
        try expect(device.window != null);
        try equal(.receive, device.radio().state());
        medium.advance(15_000);
        try equal(.sleep, device.radio().state());
    }
}

test "raw sleep finishes a reception and ACK and preserves an active timed window" {
    for ([_]bool{ false, true }) |timed| {
        var medium = sim.Medium.init(std.testing.allocator, 26);
        defer medium.deinit();
        var script: Script = .{};
        var rcp: Rcp = undefined;
        const device = try init(&rcp, &medium, &script, true);
        defer rcp.deinit();
        set_address(&rcp, &script, 2, !timed);
        if (timed) {
            schedule_window(&rcp, &script, device.radio().now_us());
            medium.advance(20_001);
            try expect(device.window != null);
        }
        const peer = try peer_radio(&medium, 1);
        try peer.transmit(&.{ .bytes = &data, .channel = channel, .csma_ca = false });
        medium.advance(200);
        try expect(device.owned != null);
        command(&rcp, &script, &.{ 0x81, 3, 0x37, 0 });
        try expect(device.owned != null);
        medium.advance(2200);
        rcp.process();
        rcp.process();
        try equal(2, medium.frames().len);
        _ = try rx_timestamp(script.output[0..script.len]);
        try equal(@as(sim.Radio.State, if (timed) .receive else .sleep), device.radio().state());
        medium.advance(15_000);
        try equal(.sleep, device.radio().state());
    }
}

test "sleep, disable and either Spinel reset handle an undrained hardware fault" {
    const sleep = &[_]u8{ 0x81, 3, 0x37, 0 };
    const disable = &[_]u8{ 0x81, 3, 0x20, 0 };
    for ([_][]const u8{ sleep, disable, &stack_reset, &platform_reset }, 0..) |request, i| {
        var medium = sim.Medium.init(std.testing.allocator, 27);
        defer medium.deinit();
        var script: Script = .{};
        var rcp: Rcp = undefined;
        const device = try init(&rcp, &medium, &script, true);
        defer rcp.deinit();
        set_address(&rcp, &script, 1, true);
        install_keys(&rcp, &script);
        set_counter(&rcp, &script, 70);
        queue_tx(&rcp, &script, &secured, 0);
        medium.advance(2400);
        try equal(70, try spent_counter(&medium));
        device.inject_fault(.unexpected_disabled);
        try expect(device.radio().fault_pending().pending);
        script.len = 0;
        command(&rcp, &script, request);
        const reply: []const u8 = switch (i) {
            0 => &.{ 0x81, 6, 0x37, 0 },
            1 => &.{ 0x81, 6, 0x20, 0 },
            2 => &reset_power_on,
            else => &reset_software,
        };
        try expect(contains_frame(script.output[0..script.len], reply));
        try equal(@as(sim.Radio.State, if (i == 0) .sleep else .disabled), device.radio().state());
        try expect(!device.radio().fault_pending().pending);
        if (i >= 2) {
            set_address(&rcp, &script, 1, false);
            install_keys(&rcp, &script);
            queue_tx(&rcp, &script, &secured, 0);
            medium.advance(2400);
            rcp.process();
            try equal(326, medium.frames()[1].security.?.counter);
            try medium.audit_security(.{});
        }
    }
}

test "an undrained hardware fault leaves subsequent Spinel radio admissions coherent" {
    const Work = enum { receive, receive_at, tx, scan };
    for ([_]Work{ .receive, .receive_at, .tx, .scan }) |work| {
        var medium = sim.Medium.init(std.testing.allocator, 29);
        defer medium.deinit();
        var script: Script = .{};
        var rcp: Rcp = undefined;
        const device = try init(&rcp, &medium, &script, true);
        defer rcp.deinit();
        set_address(&rcp, &script, 1, false);
        prepare_scan(&rcp, &script, 10);
        device.inject_fault(.unexpected_disabled);
        try expect(device.radio().fault_pending().pending);
        script.len = 0;
        switch (work) {
            .receive => command(&rcp, &script, &.{ 0x81, 3, 0x37, 1 }),
            .receive_at => schedule_window(&rcp, &script, device.radio().now_us()),
            .tx => queue_tx(&rcp, &script, &data, 0),
            .scan => command(&rcp, &script, &.{ 0x81, 3, 0x30, 2 }),
        }
        try expect(!device.radio().fault_pending().pending);
        try equal(@as(sim.Radio.State, switch (work) {
            .receive => .receive,
            .receive_at => .sleep,
            .tx => .transmit,
            .scan => .energy_scan,
        }), device.radio().state());
        if (work == .receive_at) {
            try expect(contains_frame(script.output[0..script.len], &.{ 0x81, 6, 0, 1 }));
            schedule_window(&rcp, &script, device.radio().now_us());
            try expect(device.next_window != null);
        }
    }
}

test "a beacon request started from sleep keeps RX on for the response" {
    var medium = sim.Medium.init(std.testing.allocator, 14);
    defer medium.deinit();
    var script: Script = .{};
    var rcp: Rcp = undefined;
    const device = try init(&rcp, &medium, &script, true);
    defer rcp.deinit();
    set_address(&rcp, &script, 1, false);
    try equal(.sleep, device.radio().state());

    const beacon_request = [_]u8{ 0x03, 0x08, 9, 0xff, 0xff, 0xff, 0xff, 0x07 };
    const beacon = [_]u8{ 0x00, 0x80, 2, 0x34, 0x12, 2, 0, 0xff, 0xcf, 0 };
    queue_tx(&rcp, &script, &beacon_request, 0);
    medium.advance(3000);
    rcp.process();
    try equal(.receive, device.radio().state());
    const peer = try peer_radio(&medium, 2);
    try peer.transmit(&.{ .bytes = &beacon, .channel = channel, .csma_ca = false });
    medium.advance(2000);
    rcp.process();
    rcp.process();
    _ = try rx_timestamp(script.output[0..script.len]);
}

fn reset_backlogged_hdlc(dtr_drop: bool) !void {
    var medium = sim.Medium.init(std.testing.allocator, 15);
    defer medium.deinit();
    var script: Script = .{};
    var rcp: Rcp = undefined;
    _ = try init(&rcp, &medium, &script, !dtr_drop);
    defer rcp.deinit();
    if (dtr_drop) start_usb(&rcp, &script, &medium);
    set_address(&rcp, &script, 2, true);
    const peer = try peer_radio(&medium, 1);
    var escaped: [120]u8 = @splat(0x7e);
    escaped[0..9].* = .{ 0x41, 0x98, 9, 0x34, 0x12, 2, 0, 1, 0 };
    script.len = 0;
    script.complete = false;
    command(&rcp, &script, &protocol_get);
    for (0..14) |_| {
        try peer.transmit(&.{ .bytes = &escaped, .channel = channel, .csma_ca = false });
        medium.advance(5000);
        while (peer.poll() != null) {}
        rcp.process();
    }
    script.complete = true;
    rcp.process();
    script.complete = false;
    const partial = script.pending orelse return error.NoBacklog;
    // The next encoded byte needs one or two slots, so either length can be full.
    try expect(partial.len >= 2047 and partial.len <= 2048);
    try expect(partial[partial.len - 1] != 0x7e);
    script.submit_through_escape();
    if (dtr_drop) {
        script.drive(false);
        rcp.process();
        script.drive(true);
        rcp.process();
        medium.advance(10_000);
        rcp.process();
    } else command(&rcp, &script, &stack_reset);
    try equal(1, script.aborts);
    script.complete = true;
    command(&rcp, &script, &protocol_get);
    try expect_after_fragment(script.output[0..script.len], &.{
        if (dtr_drop) &reset_software else &reset_power_on,
        &protocol_reply,
    });
}

test "stack reset starts fresh HDLC after an old chunk cut on an escape" {
    try reset_backlogged_hdlc(false);
}

test "DTR reset starts fresh HDLC after an old chunk cut on an escape" {
    try reset_backlogged_hdlc(true);
}

test "UART boot resynchronizes a host that stayed open across a chip reset" {
    var medium = sim.Medium.init(std.testing.allocator, 30);
    defer medium.deinit();
    var script: Script = .{};
    var rcp: Rcp = undefined;
    _ = try init(&rcp, &medium, &script, true);
    defer rcp.deinit();

    // The host has a partial frame from before the chip reset.
    const old_frame = encode(&script.output, &.{ 0x80, 6, 0x74, 0x7e });
    script.len = (std.mem.indexOfScalar(u8, old_frame, 0x7d) orelse return error.NoEscape) + 1;
    command(&rcp, &script, &protocol_get);
    try expect_after_fragment(script.output[0..script.len], &.{ &reset_power_on, &protocol_reply });
}

test "rolling key sequences keep accepting installations across index wrap" {
    var medium = sim.Medium.init(std.testing.allocator, 16);
    defer medium.deinit();
    var script: Script = .{};
    var rcp: Rcp = undefined;
    _ = try init(&rcp, &medium, &script, true);
    defer rcp.deinit();
    command(&rcp, &script, &phy_enable);
    for (0..140) |sequence| {
        var message = [_]u8{ 0x81, 3, 0x80, 0x10, 1, 0 } ++ @as([54]u8, @splat(0));
        message[5] = @intCast(sequence % 128 + 1);
        for (0..3) |slot| {
            const start = 6 + slot * 18;
            message[start] = 16;
            @memset(message[start + 2 ..][0..16], @intCast(sequence + slot));
        }
        script.len = 0;
        command(&rcp, &script, &message);
        try expect(contains_frame(script.output[0..script.len], &.{ 0x81, 6, 0, 0 }));
        if (sequence == 96) {
            command(&rcp, &script, &stack_reset);
            command(&rcp, &script, &phy_enable);
        }
    }
}

test "an energy scan started from sleep returns to receive with idle RX enabled" {
    var medium = sim.Medium.init(std.testing.allocator, 17);
    defer medium.deinit();
    var script: Script = .{};
    var rcp: Rcp = undefined;
    const device = try init(&rcp, &medium, &script, true);
    defer rcp.deinit();
    set_address(&rcp, &script, 1, false);
    try equal(.sleep, device.radio().state());
    command(&rcp, &script, &.{ 0x81, 3, 0x31, channel });
    command(&rcp, &script, &.{ 0x81, 3, 0x32, 20, 0 });
    command(&rcp, &script, &.{ 0x81, 3, 0x30, 2 });
    try equal(.energy_scan, device.radio().state());
    medium.advance(25_000);
    rcp.process();
    try equal(.receive, device.radio().state());
}

test "staged transmit refusal keeps the last accepted idle state" {
    for ([_]bool{ false, true }) |enabled| {
        var medium = sim.Medium.init(std.testing.allocator, 18);
        defer medium.deinit();
        var script: Script = .{};
        var rcp: Rcp = undefined;
        const device = try init(&rcp, &medium, &script, true);
        defer rcp.deinit();
        set_address(&rcp, &script, 1, false);
        command(&rcp, &script, &.{ 0x81, 3, 0x3b, @intFromBool(enabled) });
        device.hold_tx_admission = true;
        queue_tx(&rcp, &script, &data, 0);
        try equal(.sleep, device.radio().state());
        medium.advance(10_001);
        rcp.process();
        rcp.process();
        try equal(0, medium.frames().len);
        try equal(.sleep, device.radio().state());
    }
}

fn check_owned_retune(during_ack: bool) !void {
    var medium = sim.Medium.init(std.testing.allocator, 31);
    defer medium.deinit();
    var script: Script = .{};
    var rcp: Rcp = undefined;
    const device = try init(&rcp, &medium, &script, true);
    defer rcp.deinit();
    set_address(&rcp, &script, 2, true);
    const peer = try peer_radio(&medium, 1);
    try peer.transmit(&.{ .bytes = &data, .channel = channel, .csma_ca = false, .max_frame_retries = 0 });
    medium.advance(if (during_ack) 600 else 200);
    if (during_ack) {
        try expect(device.auto_ack != null);
    } else {
        try expect(device.owned != null);
    }
    command(&rcp, &script, &.{ 0x81, 3, 0x21, channel + 1 });
    try expect(contains_frame(script.output[0..script.len], &.{ 0x81, 6, 0x21, channel + 1 }));
    if (during_ack) {
        try expect(device.auto_ack != null);
    } else {
        try expect(device.owned != null);
    }
    medium.advance(2200);
    rcp.process();
    rcp.process();
    try equal(2, medium.frames().len);
    _ = try rx_timestamp(script.output[0..script.len]);
    try equal(channel + 1, device.receive_channel.?);
}

test "Spinel retune preserves an owned reception" {
    try check_owned_retune(false);
}

test "Spinel retune preserves an automatic ACK" {
    try check_owned_retune(true);
}

test "raw sleep closes a data-poll response window" {
    var medium = sim.Medium.init(std.testing.allocator, 32);
    defer medium.deinit();
    var script: Script = .{};
    var rcp: Rcp = undefined;
    const device = try init(&rcp, &medium, &script, true);
    defer rcp.deinit();
    set_address(&rcp, &script, 1, false);
    command(&rcp, &script, &.{ 0x81, 3, 0x3b, 0 });
    const peer = try peer_radio(&medium, 2);
    try peer.receive(channel);
    queue_tx(&rcp, &script, &poll_frame, 0);
    medium.advance(1600);
    try expect(device.response != null);
    command(&rcp, &script, &.{ 0x81, 3, 0x37, 0 });
    try expect(contains_frame(script.output[0..script.len], &.{ 0x81, 6, 0x37, 0 }));
    try equal(null, device.response);
    try equal(.sleep, device.radio().state());
}

test "quarantine completes an accepted raw TX with retries remaining" {
    for ([_]enum { active, retry_backoff, csma }{ .active, .retry_backoff, .csma }) |phase| {
        var medium = sim.Medium.init(std.testing.allocator, 33);
        defer medium.deinit();
        var script: Script = .{};
        var rcp: Rcp = undefined;
        const device = try init(&rcp, &medium, &script, true);
        defer rcp.deinit();
        set_address(&rcp, &script, 1, true);
        queue_tx_with_tid(&rcp, &script, &poll_frame, channel + 1, if (phase == .csma) null else 3, 2);
        try equal(.tx, rcp.adapter.phase);
        if (phase == .csma) try equal(.backoff, device.tx.?.phase);
        if (phase == .retry_backoff) {
            // The first retry has a zero backoff. Advance past each ACK
            // timeout, stopping as soon as SubMac arms a nonzero backoff.
            for (0..3) |_| {
                medium.advance(2400);
                rcp.process();
                if (rcp.adapter.phase == .receive or rcp.adapter.phase == .sleep) break;
            }
            try equal(.receive, rcp.adapter.phase);
            try expect(rcp.owner.alarms[0] != null or rcp.owner.alarms[1] != null);
        }
        const frames_before_fault = medium.frames().len;
        if (phase != .retry_backoff) try equal(@as(usize, 0), frames_before_fault);
        device.quarantined = true;
        device.inject_fault(.unexpected_disabled);
        rcp.process();
        medium.advance(10_000);
        rcp.process();
        try equal(@as(usize, 1), count_frames(script.output[0..script.len], &.{ 0x82, 6, 0, 0x8b, 0x80, 1, 0, 0 }));
        try equal(null, device.tuned_channel());
        try equal(frames_before_fault, medium.frames().len);
    }
}

test "fault aborting raw TX preserves RX-on-when-idle false" {
    var medium = sim.Medium.init(std.testing.allocator, 33);
    defer medium.deinit();
    var script: Script = .{};
    var rcp: Rcp = undefined;
    const device = try init(&rcp, &medium, &script, true);
    defer rcp.deinit();
    set_address(&rcp, &script, 1, false);
    command(&rcp, &script, &.{ 0x81, 3, 0x3b, 0 });
    queue_tx(&rcp, &script, &data, 0);
    try equal(.transmit, device.radio().state());
    device.inject_fault(.unexpected_disabled);
    rcp.process();
    rcp.process();
    try expect(contains_frame(script.output[0..script.len], &.{ 0x82, 6, 0, 0x8b, 0x80, 1, 0, 0 }));
    try equal(null, device.receive_request);
    try equal(.sleep, device.radio().state());
}

test "repeating RX-on-when-idle false keeps an explicit one-shot" {
    var medium = sim.Medium.init(std.testing.allocator, 34);
    defer medium.deinit();
    var script: Script = .{};
    var rcp: Rcp = undefined;
    const device = try init(&rcp, &medium, &script, true);
    defer rcp.deinit();
    set_address(&rcp, &script, 2, false);
    command(&rcp, &script, &.{ 0x81, 3, 0x3b, 0 });
    command(&rcp, &script, &.{ 0x81, 3, 0x37, 1 });
    const request = device.receive_request orelse return error.MissingReceive;
    command(&rcp, &script, &.{ 0x82, 3, 0x3b, 0 });
    try expect(contains_frame(script.output[0..script.len], &.{ 0x82, 6, 0, 0 }));
    try equal(@as(?u64, request), device.receive_request);
}

test "invalid PHY_CHAN leaves the previous streaming channel intact" {
    var medium = sim.Medium.init(std.testing.allocator, 35);
    defer medium.deinit();
    var script: Script = .{};
    var rcp: Rcp = undefined;
    const device = try init(&rcp, &medium, &script, true);
    defer rcp.deinit();
    set_address(&rcp, &script, 2, true);
    for ([_][]const u8{ &.{5}, &.{ 0x8f, 2 } }) |invalid| {
        var message = [_]u8{ 0x82, 3, 0x21, 0, 0 };
        @memcpy(message[3..][0..invalid.len], invalid);
        command(&rcp, &script, message[0 .. 3 + invalid.len]);
        try expect(contains_frame(script.output[0..script.len], &.{ 0x82, 6, 0, 3 }));
        command(&rcp, &script, &.{ 0x83, 2, 0x21 });
        try expect(contains_frame(script.output[0..script.len], &.{ 0x83, 6, 0x21, channel }));
        try equal(channel, device.receive_channel.?);
    }
}

test "raw stream rejects a previously stored invalid channel" {
    var medium = sim.Medium.init(std.testing.allocator, 36);
    defer medium.deinit();
    var script: Script = .{};
    var rcp: Rcp = undefined;
    const device = try init(&rcp, &medium, &script, true);
    defer rcp.deinit();
    set_address(&rcp, &script, 2, false);
    // The direct LinkRaw channel setter can supply a channel without Spinel validation.
    try expect(ot.c.otLinkSetChannel(rcp.instance, 5) == ot.c.OT_ERROR_NONE);
    command(&rcp, &script, &.{ 0x82, 3, 0x37, 1 });
    try expect(contains_frame(script.output[0..script.len], &.{ 0x82, 6, 0, 3 }));
    try equal(.sleep, device.radio().state());
    command(&rcp, &script, &.{ 0x83, 2, 0x37 });
    try expect(contains_frame(script.output[0..script.len], &.{ 0x83, 6, 0x37, 0 }));
}

test "Spinel admits windows and waits on TX and scans during an owned exchange" {
    const Work = enum { receive_at, tx, scan, disable };
    for ([_]Work{ .receive_at, .tx, .scan, .disable }) |work| {
        for ([_]bool{ false, true }) |during_ack| {
            var medium = sim.Medium.init(std.testing.allocator, 37);
            defer medium.deinit();
            var script: Script = .{};
            var rcp: Rcp = undefined;
            const device = try init(&rcp, &medium, &script, true);
            defer rcp.deinit();
            set_address(&rcp, &script, 2, true);
            prepare_scan(&rcp, &script, 5);
            const peer = try peer_radio(&medium, 1);
            try peer.transmit(&.{ .bytes = &data, .channel = channel, .csma_ca = false, .max_frame_retries = 0 });
            medium.advance(if (during_ack) 600 else 200);
            if (during_ack) try expect(device.auto_ack != null) else try expect(device.owned != null);
            script.len = 0;
            switch (work) {
                .receive_at => {
                    schedule_window(&rcp, &script, device.radio().now_us());
                    try expect(device.next_window != null);
                },
                .tx => {
                    queue_tx(&rcp, &script, &data, 0);
                    try equal(null, device.tx);
                },
                .scan => {
                    command(&rcp, &script, &.{ 0x81, 3, 0x30, 2 });
                    try equal(null, device.measurement);
                },
                .disable => {
                    command(&rcp, &script, &.{ 0x81, 3, 0x20, 0 });
                    try equal(.disabled, device.radio().state());
                    try equal(null, device.owned);
                    try equal(null, device.auto_ack);
                    medium.advance(2200);
                    rcp.process();
                    try std.testing.expectError(error.NoReceivedRadioFrame, rx_timestamp(script.output[0..script.len]));
                    continue;
                },
            }
            medium.advance(2200);
            rcp.process();
            rcp.process();
            try equal(2, medium.frames().len);
            _ = try rx_timestamp(script.output[0..script.len]);
            try equal(@as(sim.Radio.State, switch (work) {
                .receive_at => .receive,
                .tx => .transmit,
                .scan => .energy_scan,
                .disable => unreachable,
            }), device.radio().state());
        }
    }
}

test "Spinel ordinary operations take precedence over an active timed window" {
    const Work = enum { receive, receive_at, tx, scan, disable };
    for ([_]Work{ .receive, .receive_at, .tx, .scan, .disable }) |work| {
        var medium = sim.Medium.init(std.testing.allocator, 38);
        defer medium.deinit();
        var script: Script = .{};
        var rcp: Rcp = undefined;
        const device = try init(&rcp, &medium, &script, true);
        defer rcp.deinit();
        set_address(&rcp, &script, 1, false);
        command(&rcp, &script, &.{ 0x81, 3, 0x3b, 0 });
        prepare_scan(&rcp, &script, 3);
        schedule_window(&rcp, &script, device.radio().now_us());
        medium.advance(20_001);
        const window = device.window orelse return error.MissingWindow;
        try equal(.receive, device.radio().state());
        switch (work) {
            .receive => {
                command(&rcp, &script, &.{ 0x81, 3, 0x21, channel + 1 });
                command(&rcp, &script, &.{ 0x81, 3, 0x37, 1 });
                try equal(channel + 1, device.receive_channel.?);
                try expect(device.receive_request != null);
            },
            .receive_at => {
                schedule_window(&rcp, &script, device.radio().now_us());
                try expect(device.next_window != null);
            },
            .tx => {
                queue_tx(&rcp, &script, &data, 0);
                try equal(.transmit, device.radio().state());
                medium.advance(3000);
                rcp.process();
                try equal(.receive, device.radio().state());
            },
            .scan => {
                command(&rcp, &script, &.{ 0x81, 3, 0x30, 2 });
                try equal(.energy_scan, device.radio().state());
            },
            .disable => {
                command(&rcp, &script, &.{ 0x81, 3, 0x20, 0 });
                try equal(null, device.window);
                try equal(.disabled, device.radio().state());
                continue;
            },
        }
        try equal(window, device.window.?);
    }
}

test "PHY_CHAN reports HAL refusal and rolls back the link channel" {
    const Reject = struct {
        fn receive(ptr: *anyopaque, requested: u8) sim.Radio.Error!void {
            if (requested == channel + 1) return error.Busy;
            return sim.SimRadio.receive_after_exchange(ptr, requested);
        }
    };
    var medium = sim.Medium.init(std.testing.allocator, 39);
    defer medium.deinit();
    var script: Script = .{};
    var rcp: Rcp = undefined;
    const device = try init(&rcp, &medium, &script, true);
    defer rcp.deinit();
    rcp.radio_state.receive_after_exchange = Reject.receive;
    set_address(&rcp, &script, 2, true);

    command(&rcp, &script, &.{ 0x82, 3, 0x21, channel + 1 });
    try expect(contains_frame(script.output[0..script.len], &.{ 0x82, 6, 0, 12 }));
    command(&rcp, &script, &.{ 0x83, 2, 0x21 });
    try expect(contains_frame(script.output[0..script.len], &.{ 0x83, 6, 0x21, channel }));
    try equal(channel, device.receive_channel.?);
}

test "fault during final ACK wait does not invent a one-shot" {
    var medium = sim.Medium.init(std.testing.allocator, 40);
    defer medium.deinit();
    var script: Script = .{};
    var rcp: Rcp = undefined;
    const device = try init(&rcp, &medium, &script, true);
    defer rcp.deinit();
    set_address(&rcp, &script, 1, false);
    command(&rcp, &script, &.{ 0x81, 3, 0x3b, 0 });
    queue_tx(&rcp, &script, &data, 0);
    medium.advance(600);
    try equal(.waiting_ack, device.tx.?.phase);
    device.inject_fault(.unexpected_disabled);
    rcp.process();
    rcp.process();
    try expect(contains_frame(script.output[0..script.len], &.{ 0x82, 6, 0, 17, 0, 0 }));
    try equal(null, device.receive_request);
    try equal(.sleep, device.radio().state());
}

test "fault after a received frame does not resurrect its consumed one-shot" {
    var medium = sim.Medium.init(std.testing.allocator, 41);
    defer medium.deinit();
    var script: Script = .{};
    var rcp: Rcp = undefined;
    const device = try init(&rcp, &medium, &script, true);
    defer rcp.deinit();
    set_address(&rcp, &script, 2, false);
    command(&rcp, &script, &.{ 0x81, 3, 0x3b, 0 });
    command(&rcp, &script, &.{ 0x81, 3, 0x37, 1 });
    try expect(device.receive_request != null);
    const peer = try peer_radio(&medium, 1);
    try peer.transmit(&.{ .bytes = &data, .channel = channel, .csma_ca = false, .max_frame_retries = 0 });
    medium.advance(2400);
    // The HAL consumed the request before foreground delivered the queued frame.
    try equal(null, device.receive_request);
    device.inject_fault(.unexpected_disabled);
    rcp.process();
    rcp.process();
    _ = try rx_timestamp(script.output[0..script.len]);
    try equal(null, device.receive_request);
    try equal(.sleep, device.radio().state());
}

test "redundant PHY_CHAN and stream enable do not renew an owned one-shot" {
    for ([_][]const u8{ &.{ 0x82, 3, 0x21, channel }, &.{ 0x82, 3, 0x37, 1 } }) |repeat| {
        var medium = sim.Medium.init(std.testing.allocator, 42);
        defer medium.deinit();
        var script: Script = .{};
        var rcp: Rcp = undefined;
        const device = try init(&rcp, &medium, &script, true);
        defer rcp.deinit();
        set_address(&rcp, &script, 2, false);
        command(&rcp, &script, &.{ 0x81, 3, 0x3b, 0 });
        command(&rcp, &script, &.{ 0x81, 3, 0x37, 1 });
        const request = device.receive_request orelse return error.MissingReceive;
        const peer = try peer_radio(&medium, 1);
        const tx: sim.Radio.TxRequest = .{ .bytes = &data, .channel = channel, .csma_ca = false, .max_frame_retries = 0 };
        try peer.transmit(&tx);
        medium.advance(200);
        try expect(device.owned != null);
        command(&rcp, &script, repeat);
        try equal(@as(?u64, request), device.receive_request);
        medium.advance(2200);
        rcp.process();
        rcp.process();
        _ = try rx_timestamp(script.output[0..script.len]);
        try equal(.sleep, device.radio().state());
        // Drain the peer's terminal before sending a second frame.
        while (peer.poll() != null) {}
        try peer.transmit(&tx);
        medium.advance(2400);
        try equal(3, medium.frames().len);
    }
}

test "fault recovery restores a genuinely unconsumed one-shot" {
    var medium = sim.Medium.init(std.testing.allocator, 43);
    defer medium.deinit();
    var script: Script = .{};
    var rcp: Rcp = undefined;
    const device = try init(&rcp, &medium, &script, true);
    defer rcp.deinit();
    set_address(&rcp, &script, 2, false);
    command(&rcp, &script, &.{ 0x81, 3, 0x3b, 0 });
    command(&rcp, &script, &.{ 0x81, 3, 0x37, 1 });
    try expect(device.receive_request != null);
    device.inject_fault(.unexpected_disabled);
    rcp.process();
    try expect(device.receive_request != null);
    try equal(channel, device.receive_channel.?);
    const peer = try peer_radio(&medium, 1);
    try peer.transmit(&.{ .bytes = &data, .channel = channel, .csma_ca = false, .max_frame_retries = 0 });
    medium.advance(2400);
    rcp.process();
    rcp.process();
    _ = try rx_timestamp(script.output[0..script.len]);
    try equal(null, device.receive_request);
    try equal(.sleep, device.radio().state());
}

fn check_rejected_tx_channel(explicit_post_tx_channel: bool) !void {
    var medium = sim.Medium.init(std.testing.allocator, 44);
    defer medium.deinit();
    var script: Script = .{};
    var rcp: Rcp = undefined;
    const device = try init(&rcp, &medium, &script, true);
    defer rcp.deinit();
    set_address(&rcp, &script, 2, true);
    const sample = script.len;
    const request = [_]u8{ 0x82, 3, 0x71, data.len + 2, 0 } ++ data ++
        [_]u8{ 0, 0, 5, 0, 0, 0 };
    const with_rx_channel = request ++ @as([11]u8, @splat(0)) ++ [_]u8{channel + 1};
    command(&rcp, &script, if (explicit_post_tx_channel) &with_rx_channel else &request);
    // The native status is SPINEL_STATUS_STACK_NATIVE__BEGIN + OT_ERROR_ABORT.
    try expect(contains_frame(script.output[sample..script.len], &.{ 0x82, 6, 0, 0x8b, 0x80, 1, 0, 0 }));
    try equal(0, medium.frames().len);
    try equal(channel, rcp.adapter.rx_channel);
    try equal(channel, device.receive_channel.?);
    try equal(.receive, device.radio().state());
    command(&rcp, &script, &.{ 0x81, 2, 0x26 });
    try expect(contains_frame(script.output[sample..script.len], &.{ 0x81, 6, 0x26, @bitCast(@as(i8, -105)) }));
}

test "an out-of-band STREAM_RAW channel leaves RSSI and the listening channel intact" {
    try check_rejected_tx_channel(false);
    try check_rejected_tx_channel(true);
}

test "fault during a poll window restores the RCP's accepted Receive" {
    var medium = sim.Medium.init(std.testing.allocator, 45);
    defer medium.deinit();
    var script: Script = .{};
    var rcp: Rcp = undefined;
    const device = try init(&rcp, &medium, &script, true);
    defer rcp.deinit();
    set_address(&rcp, &script, 1, false);
    command(&rcp, &script, &.{ 0x81, 3, 0x3b, 0 });
    const peer = try peer_radio(&medium, 2);
    try peer.receive(channel);
    queue_tx(&rcp, &script, &poll_frame, 0);
    medium.advance(1600);
    rcp.process();
    try expect(device.response != null);
    command(&rcp, &script, &.{ 0x81, 3, 0x37, 1 });
    try expect(contains_frame(script.output[0..script.len], &.{ 0x81, 6, 0x37, 1 }));
    device.inject_fault(.unexpected_disabled);
    rcp.process();
    try equal(.receive, device.radio().state());
    try expect(device.receive_request != null);
    try equal(channel, device.receive_channel.?);
}

test "bootloader reset without a hook returns unimplemented and keeps Spinel live" {
    var medium = sim.Medium.init(std.testing.allocator, 46);
    defer medium.deinit();
    var script: Script = .{};
    var rcp: Rcp = undefined;
    _ = try init(&rcp, &medium, &script, true);
    defer rcp.deinit();
    for ([_]u8{ 0x81, 0x80 }) |header| {
        const start = script.len;
        command(&rcp, &script, &.{ header, 1, 3 });
        try expect(contains_frame(script.output[start..script.len], &.{ header, 6, 0, 2 }));
    }
    try equal(0, script.aborts);
    command(&rcp, &script, &.{ 0x82, 0 });
    try expect(contains_frame(script.output[0..script.len], &.{ 0x82, 6, 0, 0 }));
}

fn check_bootloader_ordering(tid: u8) !void {
    const Hook = struct {
        var script: *Script = undefined;
        var wire_len: ?usize = null;
        fn enter() void {
            std.debug.assert(wire_len == null);
            wire_len = script.len;
        }
    };
    var medium = sim.Medium.init(std.testing.allocator, 47);
    defer medium.deinit();
    var script: Script = .{ .bootloader = Hook.enter };
    Hook.script = &script;
    Hook.wire_len = null;
    var rcp: Rcp = undefined;
    const device = try init(&rcp, &medium, &script, true);
    defer rcp.deinit();
    set_address(&rcp, &script, 1, true);
    script.len = 0;
    script.complete = false;

    var packet: [32]u8 = undefined;
    script.input = encode(&packet, &.{ 0x81, 2, 0x21 });
    rcp.process();
    try expect(script.pending != null);
    script.input = encode(&packet, &.{ 0x80 | tid, 1, 3 });
    rcp.process();
    rcp.process();
    try equal(null, Hook.wire_len);
    try equal(0, script.len);
    try equal(.receive, device.radio().state());

    script.complete = true;
    rcp.process();
    if (tid != 0) try equal(null, Hook.wire_len);
    for (0..4) |_| rcp.process();
    const wire_len = Hook.wire_len orelse return error.BootloaderNotCalled;
    try equal(script.len, wire_len);
    var reader: WireReader = .{ .wire = script.output[0..wire_len] };
    try std.testing.expectEqualSlices(u8, &.{ 0x81, 6, 0x21, channel }, (try reader.next()).?);
    if (tid != 0) try std.testing.expectEqualSlices(u8, &.{ 0x80 | tid, 6, 0, 0 }, (try reader.next()).?);
    try equal(null, try reader.next());
    try equal(.disabled, device.radio().state());
}

test "bootloader hook drains earlier replies and acknowledges tagged resets before entry" {
    try check_bootloader_ordering(0); // SpinelDriver::SendReset uses TID zero.
    try check_bootloader_ordering(2);
}

const contract = @import("receive_contract");

const ContractFixture = struct {
    medium: sim.Medium,
    script: Script,
    rcp: Rcp,
    device: *sim.SimRadio,
    peer: sim.Radio,
    window_start: u64 = 0,

    pub fn init(self: *ContractFixture) !void {
        self.medium = sim.Medium.init(std.testing.allocator, 51);
        errdefer self.medium.deinit();
        self.script = .{};
        self.window_start = 0;
        self.device = try init_rcp(&self.rcp, &self.medium, &self.script, true);
        errdefer self.rcp.deinit();
        self.peer = try peer_radio(&self.medium, 2);
        set_address(&self.rcp, &self.script, 2, false);
        command(&self.rcp, &self.script, &.{ 0x81, 3, 0x3b, 0 });
    }

    pub fn deinit(self: *ContractFixture) void {
        self.rcp.deinit();
        self.medium.deinit();
    }

    pub fn step(self: *ContractFixture, action: contract.Step) !contract.Observation {
        self.script.len = 0;
        switch (action) {
            .receive_a, .receive_b, .receive_c => {
                const target: u8 = switch (action) {
                    .receive_a => channel,
                    .receive_b => channel + 1,
                    .receive_c => channel + 2,
                    else => unreachable,
                };
                command(&self.rcp, &self.script, &.{ 0x81, 3, 0x21, target });
                if (!contains_frame(self.script.output[0..self.script.len], &.{ 0x81, 6, 0x21, target })) return error.ChannelRejected;
                command(&self.rcp, &self.script, &.{ 0x81, 3, 0x37, 1 });
            },
            .policy_on, .policy_off => command(&self.rcp, &self.script, &.{ 0x81, 3, 0x3b, @intFromBool(action == .policy_on) }),
            .sleep => command(&self.rcp, &self.script, &.{ 0x81, 3, 0x37, 0 }),
            .enable, .disable => {
                command(&self.rcp, &self.script, &.{ 0x81, 3, 0x20, @intFromBool(action == .enable) });
                if (action == .disable) {
                    const attempts = self.medium.frames().len;
                    self.device.hold_tx_admission = false;
                    self.medium.advance(15_000);
                    self.rcp.process();
                    try equal(attempts, self.medium.frames().len);
                }
            },
            .receive_at => {
                self.window_start = self.medium.now_us + 20_000;
                schedule_window(&self.rcp, &self.script, self.device.radio().now_us());
            },
            .window_start => self.medium.run_until(self.window_start),
            .window_end => self.medium.run_until(self.window_start + 15_000),
            .scan => {
                command(&self.rcp, &self.script, &.{ 0x81, 3, 0x31, channel + 1 });
                command(&self.rcp, &self.script, &.{ 0x81, 3, 0x32, 2, 0 });
                command(&self.rcp, &self.script, &.{ 0x81, 3, 0x30, 2 });
                self.medium.advance(2500);
            },
            // Seed the outcome of a verified sender ACK with frame pending.
            // The separate data-poll tests exercise obtaining that ACK on air.
            .open_poll => self.device.response = .{ .channel = channel, .start = self.medium.now_us, .end = self.medium.now_us + 20_000 },
            .retire_poll => self.medium.run_until(self.device.response.?.end),
            .fault => self.device.inject_fault(.unexpected_disabled),
            .sleep_poll_tx => try self.sleep_during_poll(false),
            .fault_retune_enable => {
                self.device.inject_fault(.unexpected_disabled);
                retune_and_enable_idle_rx(&self.rcp, &self.script);
                const output = self.script.output[0..self.script.len];
                try expect(contains_frame(output, &.{ 0x82, 6, 0x21, channel + 1 }));
                try expect(contains_frame(output, &.{ 0x83, 6, 0, 0 }));
            },
            .frame, .bad_crc, .filtered => {
                const target = self.listening_channel() orelse return error.NotListening;
                var bytes = data;
                bytes[0] &= ~@as(u8, 0x20); // Keep the injected frame independent of sender ACK timing.
                if (action == .filtered) bytes[5] = 5;
                if (action == .bad_crc) self.medium.corrupt_next_fcs(1, any_frame, null);
                try self.peer.transmit(&.{ .bytes = &bytes, .channel = target, .csma_ca = false });
                self.medium.advance(1400);
                while (self.peer.poll() != null) {}
            },
            .stage_tx => {
                self.device.hold_tx_admission = true;
                self.send(.tx_sent);
                try equal(.tx_staged, self.rcp.adapter.phase);
            },
            .admit_tx, .resume_retry => {
                self.device.hold_tx_admission = false;
                if (action == .resume_retry) self.medium.advance(4000);
                const attempts = self.medium.frames().len;
                self.rcp.process();
                self.medium.advance(6000);
                try equal(attempts + 1, self.medium.frames().len);
            },
            .reject_tx => {
                self.device.hold_tx_admission = false;
                self.device.reject_tx_admission = true;
                self.rcp.process();
                self.device.reject_tx_admission = false;
            },
            .retry_no_ack, .retry_ack_fault => {
                self.send(action);
                self.medium.advance(600);
                try equal(.waiting_ack, (self.device.tx orelse return error.MissingAttempt).phase);
                self.device.hold_tx_admission = true;
                if (action == .retry_ack_fault)
                    self.device.inject_fault(.unexpected_disabled)
                else
                    self.medium.advance(2400);
            },
            .tx_sent, .tx_acked, .tx_no_ack, .tx_cca_fail, .tx_miss, .tx_fault, .tx_ack_fault, .tx_alt_sent, .tx_alt_miss, .tx_alt_fault => {
                if (action == .tx_acked) try self.peer.receive(channel + 1);
                if (action == .tx_cca_fail) {
                    var carrier = data ++ @as([105]u8, @splat(0));
                    carrier[0] &= ~@as(u8, 0x20);
                    carrier[5] = 5;
                    try self.peer.transmit(&.{ .bytes = &carrier, .channel = channel + 1, .csma_ca = false });
                    self.medium.advance(1);
                }
                self.send(action);
                switch (action) {
                    .tx_fault => self.device.inject_fault(.unexpected_disabled),
                    .tx_ack_fault, .tx_alt_fault => {
                        self.medium.advance(600);
                        try equal(.waiting_ack, (self.device.tx orelse return error.MissingAttempt).phase);
                        self.device.inject_fault(.unexpected_disabled);
                    },
                    else => self.medium.advance(7000),
                }
                if (action == .tx_acked) try self.peer.sleep();
                while (self.peer.poll() != null) {}
            },
        }
        self.rcp.process();
        self.rcp.process();

        var event: contract.Event = if (action == .fault_retune_enable) .ok else .none;
        var reader: WireReader = .{ .wire = self.script.output[0..self.script.len] };
        while (try reader.next()) |frame| {
            if (frame.len >= 5 and std.mem.eql(u8, frame[0..3], &.{ 0x80, 6, 0x71 }) and
                (frame[3] != 0 or frame[4] != 0)) event = .frame;
            if (frame.len >= 4 and std.mem.eql(u8, frame[0..3], &.{ 0x81, 6, 0 }) and frame[3] != 0)
                return error.PropertyRejected;
            if (frame.len >= 3 and frame[0] == 0x81 and frame[1] == 6) event = .ok;
            if (frame.len > 3 and std.mem.eql(u8, frame[0..3], &.{ 0x80, 6, 0x39 })) event = .scan_done;
            if (frame.len >= 6 and std.mem.eql(u8, frame[0..3], &.{ 0x82, 6, 0 })) {
                event = switch (frame[3]) {
                    0 => if (frame.len > 7 and frame[6] != 0) .acked else .sent,
                    17 => .no_ack,
                    18 => if (action == .reject_tx) .rejected else .cca_fail,
                    // Spinel wraps the native abort value used for a fault or a timed miss.
                    0x8b => switch (action) {
                        .tx_miss, .tx_alt_miss => .missed,
                        .reject_tx => .rejected,
                        else => .aborted,
                    },
                    else => return error.UnexpectedTxStatus,
                };
            }
        }
        if (action == .retry_no_ack or action == .retry_ack_fault) {
            try equal(null, self.device.tx);
            try expect(self.rcp.adapter.phase == .tx_staged or self.rcp.owner.alarms[1] != null);
        }
        const actual = self.listening_channel();
        return .{
            .event = event,
            .listening = if (actual) |value| switch (value) {
                channel => .a,
                channel + 1 => .b,
                channel + 2 => .c,
                else => return error.UnexpectedChannel,
            } else null,
        };
    }

    fn sleep_during_poll(self: *ContractFixture, staged: bool) !void {
        const prior = self.medium.frames().len;
        // The poll fixture uses sender 1 and peer 2.
        command(&self.rcp, &self.script, &.{ 0x81, 3, 0x35, 1, 0 });
        try self.peer.receive(channel);
        self.device.hold_tx_admission = staged;
        queue_tx(&self.rcp, &self.script, &poll_frame, 0);
        if (staged) {
            try equal(.tx_staged, self.rcp.adapter.phase);
        } else try equal(.transmit, self.device.radio().state());
        command(&self.rcp, &self.script, &.{ 0x81, 3, 0x37, 0 });
        try expect(contains_frame(self.script.output[0..self.script.len], &.{ 0x81, 6, 0x37, 0 }));
        self.device.hold_tx_admission = false;
        self.rcp.process();
        self.medium.advance(1600);
        try equal(prior + 2, self.medium.frames().len);
        try expect(self.medium.frames()[prior + 1].bytes()[0] & 0x10 != 0);
        while (self.peer.poll() != null) {}
        var reply = data;
        reply[5] = 1;
        reply[7] = 2;
        try self.peer.transmit(&.{ .bytes = &reply, .channel = channel, .csma_ca = false, .max_frame_retries = 0 });
        self.medium.advance(2400);
        try equal(prior + 3, self.medium.frames().len);
        try equal(null, self.device.response);
        while (self.peer.poll() != null) {}
        try self.peer.sleep();
        self.rcp.process();
        command(&self.rcp, &self.script, &.{ 0x84, 3, 0x35, 2, 0 });
    }

    fn listening_channel(self: *const ContractFixture) ?u8 {
        return self.device.tuned_channel();
    }

    fn send(self: *ContractFixture, action: contract.Step) void {
        const ack_requested = switch (action) {
            .tx_acked, .tx_no_ack, .tx_ack_fault, .tx_alt_fault, .retry_no_ack, .retry_ack_fault => true,
            else => false,
        };
        const retries: u8 = switch (action) {
            .retry_no_ack, .retry_ack_fault => 1,
            else => 0,
        };
        const post_tx_channel: u8 = switch (action) {
            .tx_alt_sent, .tx_alt_miss, .tx_alt_fault => channel + 2,
            else => channel + 1,
        };
        var request = [_]u8{ 0x82, 3, 0x71, data.len + 2, 0 } ++ data ++
            [_]u8{ 0, 0, channel + 1, 0, retries, @intFromBool(action == .tx_cca_fail), 0, 0, 0 } ++
            @as([8]u8, @splat(0)) ++ [_]u8{post_tx_channel};
        if (!ack_requested) request[5] &= ~@as(u8, 0x20);
        if (action == .tx_miss or action == .tx_alt_miss)
            std.mem.writeInt(u32, request[request.len - 5 ..][0..4], @truncate(self.device.radio().now_us()), .little);
        command(&self.rcp, &self.script, &request);
    }

    fn any_frame(_: ?*anyopaque, _: *const sim.AirFrame) bool {
        return true;
    }
};

const init_rcp = init;

test "RCP simulator follows bounded receive contract traces" {
    try contract.check(ContractFixture);
}

test "raw sleep before the Frame Pending ACK prevents a peer response before foreground runs" {
    var fixture: ContractFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const result = try fixture.step(.sleep_poll_tx);
    try equal(contract.Event.acked, result.event);
    try equal(null, result.listening);
}

test "raw sleep while a poll is staged suppresses the window at TX admission" {
    var fixture: ContractFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.sleep_during_poll(true);
    try equal(null, fixture.listening_channel());
    try expect(contains_frame(fixture.script.output[0..fixture.script.len], &.{ 0x81, 6, 0x37, 0 }));
}

test "Nordic Spinel fault and session traces" {
    const nrf = @import("nordic_fixture");
    if (!nrf.available) return error.SkipZigTest;
    try session_traces(.Nordic, nrf);
}

const Platform = enum { Nordic, EFR32 };

pub fn session_traces(comptime target: Platform, comptime platform: type) !void {
    const label = @tagName(target);
    const Step = contract.SessionModel.Step;
    const coex = platform.SpinelFixture.coexistence;
    var random = std.Random.DefaultPrng.init(51013);
    var divergences = std.EnumArray(Step, usize).initFill(0);
    const count = 2048;
    for (0..count) |_| {
        const setup = [_]Step{ .native_enable, .native_disable, .idle_while_disabled, .native_enable, .native_disable, .enable };
        var trace: [setup.len + 24]Step = undefined;
        trace[0..setup.len].* = setup;
        var model: contract.SessionModel = .{ .state = .sleep };
        var settling = false;
        for (trace[setup.len..]) |*next| {
            const choices: []const Step = if (settling)
                &.{ .reopen, .bus_reset, .configuration }
            else
                session_actions(platform, model);
            next.* = choices[random.random().uintLessThan(usize, choices.len)];
            settling = switch (next.*) {
                .dtr_edge, .bus_reset, .configuration => true,
                .reopen => false,
                else => settling,
            };
            model.advance(next.*, channel);
        }
        try run_session_trace(target, platform, &trace, &divergences);
    }
    // Cover each action from every applicable phase regardless of the PRNG.
    var directed: usize = 0;
    for (std.enums.values(contract.SessionModel.State)) |phase| {
        const prefix: []const Step = switch (phase) {
            .disabled => &.{ .enable, .phy_disable },
            .sleep => &.{.enable},
            .receive => &.{ .enable, .receive },
            .energy_scan => &.{ .enable, .receive, .scan_batch },
        };
        for (session_actions(platform, .{ .state = phase })) |action| {
            var trace: [5]Step = undefined;
            @memcpy(trace[0..prefix.len], prefix);
            trace[prefix.len] = action;
            var len = prefix.len + 1;
            if (action == .tx_grant_loss) {
                trace[len] = .gain_grant;
                len += 1;
            }
            try run_session_trace(target, platform, trace[0..len], &divergences);
            directed += 1;
        }
    }
    var total: usize = 0;
    for (std.enums.values(Step)) |step| {
        const failures = divergences.get(step);
        if (failures != 0) std.debug.print(label ++ " coexistence={} {s}: {d} divergences\n", .{ coex, @tagName(step), failures });
        total += failures;
    }
    std.debug.print(label ++ " coexistence={}: {d} generated traces, {d} divergences\n", .{ coex, count + directed, total });
    try equal(@as(usize, 0), total);
}

fn session_actions(comptime platform: type, model: contract.SessionModel) []const contract.SessionModel.Step {
    const Step = contract.SessionModel.Step;
    const common = [_]Step{
        .phy_enable, .phy_disable,   .receive,    .scan_batch,       .finish_scan,
        .lose_grant, .gain_grant,    .uart_reset, .uart_stack_reset, .dtr_edge,
        .bus_reset,  .configuration,
    };
    if (model.unavailable) return &common;
    const faults = [_]Step{ .quarantine, .fault_disable, .fault_reset, .fault_dtr, .fault_configuration };
    const admissions = [_]Step{ .fault_scan, .fault_tx, .fault_tx_before_platform, .fault_tx_active, .fault_tx_csma };
    const pre_air = [_]Step{ .tx_miss, .tx_cca_fail };
    if (model.state == .receive) return if (platform.SpinelFixture.coexistence)
        &(common ++ faults ++ admissions ++ pre_air ++ [_]Step{.tx_grant_loss})
    else
        &(common ++ faults ++ admissions ++ pre_air);
    return &(common ++ faults ++ admissions);
}

fn run_session_trace(comptime target: Platform, comptime platform: type, trace: []const contract.SessionModel.Step, divergences: *std.EnumArray(contract.SessionModel.Step, usize)) !void {
    const label = @tagName(target);
    var fixture: platform.SpinelFixture = undefined;
    try fixture.init();
    defer fixture.release();
    var iface = fixture.radio.ieee802154_radio();
    var vtable = iface.vtable.*;
    vtable.energy_scan = platform.SpinelFixture.scan;
    iface.vtable = &vtable;
    var clock = @import("microzig").drivers.base.ClockDevice.TestDevice.init();
    var script: Script = .{};
    var rcp: Rcp = undefined;
    var attached = false;
    defer if (attached) {
        fixture.lose_grant();
        rcp.deinit();
    };
    var model: contract.SessionModel = .{};
    var granted = false;
    for (trace) |step| {
        const requests = fixture.requests();
        script.len = 0;
        switch (step) {
            .native_enable => {
                try iface.enable();
                _ = iface.now_us();
                _ = iface.poll();
            },
            .idle_while_disabled => {
                try iface.set_rx_on_when_idle(false);
                try iface.set_rx_on_when_idle(true);
                if (target == .Nordic) {
                    try fixture.configure_idle(false);
                    try fixture.configure_idle(true);
                } else {
                    // EFR32 resumes the idle policy on native enable. The
                    // session model starts asleep, with idle reception off.
                    try iface.set_rx_on_when_idle(false);
                }
            },
            .gain_grant => {
                fixture.grant();
                granted = model.state == .receive or model.state == .energy_scan;
            },
            .phy_disable => {
                fixture.lose_grant();
                command(&rcp, &script, &.{ 0x81, 3, 0x20, 0 });
                if (!contains_frame(script.output[0..script.len], &.{ 0x81, 6, 0x20, 0 }))
                    divergences.getPtr(step).* += 1;
            },
            .phy_enable => {
                command(&rcp, &script, &phy_enable);
                const expected: []const u8 = if (model.unavailable) &.{ 0x81, 6, 0, 1 } else &.{ 0x81, 6, 0x20, 1 };
                if (!contains_frame(script.output[0..script.len], expected)) divergences.getPtr(step).* += 1;
            },
            .quarantine, .fault_disable, .fault_reset, .fault_dtr, .fault_configuration, .fault_scan, .fault_tx, .fault_tx_before_platform, .fault_tx_active, .fault_tx_csma => {
                fixture.lose_grant();
                const scan_admission = step == .fault_scan;
                const tx_admission = switch (step) {
                    .fault_tx, .fault_tx_before_platform, .fault_tx_active, .fault_tx_csma => true,
                    else => false,
                };
                const can_admit = model.state == .receive or model.state == .sleep;
                const starts = fixture.tx_starts();
                if (scan_admission) prepare_scan(&rcp, &script, 1);
                if (can_admit and (scan_admission or step == .fault_tx)) {
                    fixture.fault_on_next_admission();
                } else if (can_admit and step == .fault_tx_before_platform) {
                    fixture.fault_on_third_probe();
                } else if (!scan_admission and !tx_admission) fixture.fault();
                switch (step) {
                    .fault_disable => command(&rcp, &script, &.{ 0x81, 3, 0x20, 0 }),
                    .fault_reset => command(&rcp, &script, &platform_reset),
                    .fault_dtr => {
                        script.drive(false);
                        script.drive(true);
                        rcp.process();
                    },
                    .fault_configuration => {
                        script.generation +%= 1;
                        rcp.process();
                    },
                    .fault_scan => {
                        var wire: [64]u8 = undefined;
                        const retune = if (can_admit) encode(&wire, &.{ 0x82, 3, 0x21, channel + 1 }).len else 0;
                        const scan = encode(wire[retune..], &.{ 0x83, 3, 0x30, 2 });
                        script.input = wire[0 .. retune + scan.len];
                        rcp.process();
                        rcp.process();
                        if (can_admit and count_frames(script.output[0..script.len], &.{ 0x82, 6, 0x21, channel + 1 }) != 1)
                            divergences.getPtr(step).* += 1;
                        const expected: []const u8 = if (can_admit) &.{ 0x83, 6, 0x30, 2 } else &.{ 0x83, 6, 0, 4 };
                        if (count_frames(script.output[0..script.len], expected) != 1)
                            divergences.getPtr(step).* += 1;
                    },
                    .fault_tx, .fault_tx_before_platform, .fault_tx_active, .fault_tx_csma => {
                        queue_tx_with_tid(&rcp, &script, &data, channel + 2, if (step == .fault_tx_csma) null else 3, 4);
                        if (!can_admit) {
                            const status: u8 = if (model.state == .disabled) 4 else 11;
                            if (count_frames(script.output[0..script.len], &.{ 0x84, 6, 0, status }) != 1)
                                divergences.getPtr(step).* += 1;
                        } else if (step == .fault_tx_active or step == .fault_tx_csma) {
                            try equal(.tx, rcp.adapter.phase);
                            fixture.fault();
                        }
                    },
                    else => rcp.process(),
                }
                if (!can_admit and (scan_admission or tx_admission)) fixture.fault();
                clock.elapse_time(10_000);
                rcp.process();
                rcp.process();
                rcp.process();
                if (!rcp.adapter.unavailable) {
                    divergences.getPtr(step).* += 1;
                } else {
                    const immediate_reply: ?[]const u8 = switch (step) {
                        .fault_disable => &.{ 0x81, 6, 0x20, 0 },
                        .fault_reset, .fault_dtr, .fault_configuration => &reset_software,
                        else => null,
                    };
                    if (immediate_reply) |reply| {
                        if (count_frames(script.output[0..script.len], reply) != 1)
                            divergences.getPtr(step).* += 1;
                    }
                    const terminal_scan = (scan_admission and can_admit) or
                        (model.state == .energy_scan and switch (step) {
                            .fault_reset, .fault_dtr, .fault_configuration => false,
                            else => true,
                        });
                    if (terminal_scan and
                        (count_frames(script.output[0..script.len], &.{ 0x80, 6, 0x39, channel, 127 }) != 1 or
                            count_frames(script.output[0..script.len], &.{ 0x80, 6, 0x30, 0 }) != 1))
                        divergences.getPtr(step).* += 1;
                    if (tx_admission and can_admit) {
                        var reader: WireReader = .{ .wire = script.output[0..script.len] };
                        var replies: usize = 0;
                        while (try reader.next()) |frame| {
                            if (frame.len == 0 or frame[0] != 0x84) continue;
                            replies += 1;
                            if (!std.mem.eql(u8, frame, &.{ 0x84, 6, 0, 0x8b, 0x80, 1, 0, 0 }))
                                divergences.getPtr(step).* += 1;
                        }
                        if (replies != 1 or fixture.tx_starts() != starts) divergences.getPtr(step).* += 1;
                    }
                    command(&rcp, &script, &phy_enable);
                    if (!contains_frame(script.output[0..script.len], &.{ 0x81, 6, 0, 1 }))
                        divergences.getPtr(step).* += 1;
                }
            },
            .uart_reset, .uart_stack_reset => {
                fixture.lose_grant();
                const Input = @import("uart_fixture").TestRx;
                var reset_wire: [16]u8 = undefined;
                var old_wire: [16]u8 = undefined;
                var fifo: [16]u8 = undefined;
                var input: Input = .{ .fifo = encode(&fifo, &.{ 0x82, 3, 0x37, 1 }) };
                const request = if (step == .uart_reset) &platform_reset else &stack_reset;
                try input.buffer(encode(&reset_wire, request), encode(&old_wire, &phy_enable));
                script.input_backend = .{ .ptr = &input, .receive = Input.receive, .abort = Input.abort };
                for (0..3) |_| rcp.process();
                // The end of a frame completes whatever is left of an old command.
                script.input_backend = null;
                script.input = &.{0x7e};
                for (0..3) |_| rcp.process();
                const reply = if (step == .uart_reset) &reset_software else &reset_power_on;
                var reader: WireReader = .{ .wire = script.output[0..script.len] };
                if (!std.mem.eql(u8, (try reader.next()) orelse &.{}, reply) or try reader.next() != null)
                    divergences.getPtr(step).* += 1;
            },
            .native_disable => {
                try iface.disable();
            },
            .enable => {
                try rcp.init(.{
                    .transport = script.transport(false),
                    .entropy = entropy,
                    .aes = aes,
                    .reset_reason = .power_on,
                    .eui64 = @splat(2),
                    .fatal = fatal,
                    .radio = iface,
                    .sleep_after_receive = platform.Radio.sleep_after_receive,
                    .transmit_with_poll_response = platform.SpinelFixture.transmit,
                    .receive_after_exchange = platform.SpinelFixture.receive,
                    .receive_intent_channel = platform.Radio.receive_intent_channel,
                    .recover_fault_receive = platform.SpinelFixture.recover,
                    .is_quarantined = platform.SpinelFixture.is_quarantined,
                    .clock = clock.clock_device(),
                });
                attached = true;
                script.drive(true);
                rcp.process();
                clock.elapse_time(10_000);
                rcp.process();
                command(&rcp, &script, &phy_enable);
                if (count_frames(script.output[0..script.len], &reset_power_on) != 1 or
                    count_frames(script.output[0..script.len], &.{ 0x81, 6, 0x20, 1 }) != 1)
                    divergences.getPtr(step).* += 1;
            },
            .receive => {
                const scanning = model.state == .energy_scan;
                if (!scanning) command(&rcp, &script, &.{ 0x82, 3, 0x21, channel });
                command(&rcp, &script, &.{ 0x81, 3, 0x37, 1 });
                if (!scanning and model.state != .disabled) {
                    fixture.grant();
                    granted = true;
                }
                const expected: []const u8 = if (scanning) &.{ 0x81, 6, 0, 4 } else &.{ 0x81, 6, 0x37, 1 };
                if (count_frames(script.output[0..script.len], expected) != 1)
                    divergences.getPtr(step).* += 1;
            },
            .tx_miss, .tx_cca_fail, .tx_grant_loss => {
                if (step != .tx_miss) {
                    fixture.grant_for_tx();
                    granted = true;
                }
                const starts = fixture.tx_starts();
                command(&rcp, &script, &.{ 0x81, 3, 0x3b, 1 });
                var request = [_]u8{ 0x84, 3, 0x71, data.len + 2, 0 } ++ data ++
                    [_]u8{ 0, 0, channel + 2, 0, 0, @intFromBool(step == .tx_cca_fail), 0, 0, 0 } ++
                    @as([8]u8, @splat(0)) ++ [_]u8{channel + 2};
                request[5] &= ~@as(u8, 0x20);
                if (step == .tx_miss)
                    std.mem.writeInt(u32, request[request.len - 5 ..][0..4], @truncate(iface.now_us()), .little);
                command(&rcp, &script, &request);
                if (step == .tx_cca_fail) try fixture.busy_cca();
                // A missed start can finish in the driver after admission.
                if (target == .EFR32 and step == .tx_miss) rcp.process();
                if (step == .tx_grant_loss) {
                    try fixture.abort_tx_at_margin();
                    granted = false;
                }
                rcp.process();
                rcp.process();
                const expected: []const u8 = if (step == .tx_cca_fail)
                    &.{ 0x84, 6, 0, 18 }
                else
                    &.{ 0x84, 6, 0, 0x8b, 0x80, 1 };
                var reader: WireReader = .{ .wire = script.output[0..script.len] };
                var replies: usize = 0;
                while (try reader.next()) |frame| {
                    if (frame.len == 0 or frame[0] != 0x84) continue;
                    if (!std.mem.startsWith(u8, frame, expected)) {
                        std.debug.print(label ++ " {s}: unexpected TX reply {x}\n", .{ @tagName(step), frame });
                        divergences.getPtr(step).* += 1;
                    }
                    replies += 1;
                }
                if (replies != 1 or fixture.tx_starts() != starts) {
                    if (divergences.get(step) == 0)
                        std.debug.print(label ++ " {s}: {d} replies, {d} TX starts, adapter phase {t}\n", .{ @tagName(step), replies, fixture.tx_starts() - starts, rcp.adapter.phase });
                    divergences.getPtr(step).* += 1;
                }
            },
            .lose_grant => {
                fixture.lose_grant();
                granted = false;
            },
            .scan_batch => {
                prepare_scan(&rcp, &script, 1);
                var bytes: [64]u8 = undefined;
                const retune_channel: ?u8 = switch (model.state) {
                    .sleep => channel,
                    .receive => channel + 1,
                    .disabled, .energy_scan => null,
                };
                if (model.state == .sleep) {
                    command(&rcp, &script, &.{ 0x81, 3, 0x37, 0 });
                    if (count_frames(script.output[0..script.len], &.{ 0x81, 6, 0x37, 0 }) != 1)
                        divergences.getPtr(step).* += 1;
                }
                const retune_len = if (retune_channel) |ch| encode(&bytes, &.{ 0x82, 3, 0x21, ch }).len else 0;
                const scan = encode(bytes[retune_len..], &.{ 0x83, 3, 0x30, 2 });
                script.input = bytes[0 .. retune_len + scan.len];
                rcp.process();
                rcp.process();
                if (retune_channel) |ch| {
                    if (count_frames(script.output[0..script.len], &.{ 0x82, 6, 0x21, ch }) != 1)
                        divergences.getPtr(step).* += 1;
                }
                const expected: []const u8 = switch (model.state) {
                    .disabled, .energy_scan => &.{ 0x83, 6, 0, 4 },
                    .receive, .sleep => &.{ 0x83, 6, 0x30, 2 },
                };
                if (count_frames(script.output[0..script.len], expected) != 1)
                    divergences.getPtr(step).* += 1;
            },
            .finish_scan => if (model.state == .energy_scan) {
                fixture.grant();
                try fixture.finish_scan();
                granted = true;
                rcp.process();
                rcp.process();
                if (count_frames(script.output[0..script.len], &.{ 0x80, 6, 0x30, 0 }) != 1)
                    divergences.getPtr(step).* += 1;
            },
            .dtr_edge, .bus_reset, .configuration => {
                var bytes: [64]u8 = undefined;
                const enable = encode(&bytes, &phy_enable);
                const receive = encode(bytes[enable.len..], &.{ 0x82, 3, 0x37, 1 });
                script.input = bytes[0 .. enable.len + receive.len];
                if (platform.SpinelFixture.coexistence) fixture.lose_grant();
                switch (step) {
                    .dtr_edge => {
                        script.drive(false);
                        script.drive(true);
                    },
                    .bus_reset => {
                        script.level = false;
                        script.generation +%= 1;
                    },
                    .configuration => script.generation +%= 1,
                    else => unreachable,
                }
                rcp.process();
            },
            .reopen => {
                script.drive(true);
                rcp.process();
                clock.elapse_time(10_000);
                rcp.process();
                if (!contains_frame(script.output[0..script.len], &reset_software))
                    divergences.getPtr(step).* += 1;
            },
        }
        const quiet = switch (step) {
            .native_enable, .native_disable, .idle_while_disabled, .gain_grant, .lose_grant, .dtr_edge, .bus_reset, .configuration => true,
            .finish_scan => model.state != .energy_scan,
            else => false,
        };
        if (quiet) {
            if (attached and (step == .gain_grant or step == .lose_grant)) rcp.process();
            if (script.len != 0) divergences.getPtr(step).* += 1;
        }
        model.advance(step, channel);
        const actual = iface.state();
        const actual_channel = platform.Radio.receive_intent_channel(iface.ptr);
        if (model.state == .disabled) granted = false;
        const physical = fixture.physical_channel();
        const expected_physical = if (model.state == .receive and (!platform.SpinelFixture.coexistence or granted)) model.channel else null;
        if (!std.mem.eql(u8, @tagName(actual), @tagName(model.state)) or model.channel != actual_channel or
            physical != expected_physical or
            (step == .native_enable and requests != fixture.requests()))
        {
            if (divergences.get(step) == 0) std.debug.print(
                label ++ " {s}: expected {t}/{?}/{?}, got {t}/{?}/{?}\n",
                .{ @tagName(step), model.state, model.channel, expected_physical, actual, actual_channel, physical },
            );
            divergences.getPtr(step).* += 1;
        }
    }
}
