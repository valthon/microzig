//! Translate HCI command packets into the per-command SoftDevice Controller API.
const std = @import("std");

const header_size = 3;
const unknown_command = 0x01;
const invalid_parameters = 0x12;
const command_credit = 1;

const Reply = enum {
    complete,
    complete_with_handle,
    status,
    unknown,
};

const Handler = *const fn (params: []const u8, returns: []u8) u8;
const Command = struct {
    opcode: u16,
    params_len: u8,
    returns_len: u8,
    reply: Reply,
    handler: ?Handler,
};

// Wire sizes from Core v6.2 Vol 4 Part E §7. Return sizes exclude the status
// byte, which sdk-nrfxlib v3.4.2 returns separately from the output struct.
fn command_table(comptime bind: anytype) []const Command {
    @setEvalBranchQuota(4000);
    return &.{
        command(bind, 0x0406, "lc_disconnect", 3, 0, .status),
        command(bind, 0x0c01, "cb_set_event_mask", 8, 0, .complete),
        command(bind, 0x0c03, "cb_reset", 0, 0, .complete),
        // The host's BR/EDR fallback has no SDC entry point.
        .{ .opcode = 0x1005, .params_len = 0, .returns_len = 0, .reply = .unknown, .handler = null },
        command(bind, 0x1009, "ip_read_bd_addr", 0, 6, .complete),
        command(bind, 0x2001, "le_set_event_mask", 8, 0, .complete),
        command(bind, 0x2002, "le_read_buffer_size", 0, 3, .complete),
        command(bind, 0x2005, "le_set_random_address", 6, 0, .complete),
        command(bind, 0x2006, "le_set_adv_params", 15, 0, .complete),
        command(bind, 0x2008, "le_set_adv_data", 32, 0, .complete),
        command(bind, 0x200a, "le_set_adv_enable", 1, 0, .complete),
        command(bind, 0x200b, "le_set_scan_params", 7, 0, .complete),
        command(bind, 0x200c, "le_set_scan_enable", 2, 0, .complete),
        command(bind, 0x200d, "le_create_conn", 25, 0, .status),
        command(bind, 0x200e, "le_create_conn_cancel", 0, 0, .complete),
        command(bind, 0x2019, "le_enable_encryption", 28, 0, .status),
        command(bind, 0x201a, "le_long_term_key_request_reply", 18, 2, .complete_with_handle),
        command(bind, 0x201b, "le_long_term_key_request_negative_reply", 2, 2, .complete_with_handle),
    };
}

fn command(
    comptime bind: anytype,
    comptime opcode: u16,
    comptime symbol: []const u8,
    comptime params_len: u8,
    comptime returns_len: u8,
    comptime reply: Reply,
) Command {
    if (returns_len > max_return_size) @compileError("HCI reply buffer is too small");
    return .{
        .opcode = opcode,
        .params_len = params_len,
        .returns_len = returns_len,
        .reply = reply,
        .handler = bind("sdc_hci_cmd_" ++ symbol, opcode, params_len, returns_len),
    };
}

fn bind_sdc(comptime symbol: []const u8, comptime opcode: u16, comptime params_len: u8, comptime returns_len: u8) Handler {
    const sdc = @import("nrf_sdc");
    const suffix = symbol["sdc_hci_cmd_".len..];
    if (@field(sdc, "SDC_HCI_OPCODE_CMD_" ++ uppercase(suffix)) != opcode)
        @compileError(symbol ++ " does not match the Nordic opcode");
    const call = @field(sdc, symbol);
    const args = @typeInfo(@TypeOf(call)).@"fn".param_types;
    const Params = if (params_len == 0) void else pointee(args[0].?);
    const Returns = if (returns_len == 0) void else pointee(args[@intFromBool(params_len != 0)].?);
    if (@typeInfo(Params) == .@"opaque") {
        // sdk-nrfxlib v3.4.2 sdc_hci_cmd_{controller_baseband,le}.h
        // declare the two event masks as byte-aligned unions with a raw
        // eight-byte member. Translate-C makes their bitfield types opaque.
        if (params_len != 8 or Returns != void or
            (Params != @import("nrf_sdc").sdc_hci_cmd_cb_set_event_mask_t and
                Params != @import("nrf_sdc").sdc_hci_cmd_le_set_event_mask_t))
            @compileError(symbol ++ " has an unsupported opaque parameter");
        return &struct {
            fn invoke(params: []const u8, _: []u8) u8 {
                const mask = params[0..8].*;
                const input: *const Params = @ptrCast(&mask);
                return call(input);
            }
        }.invoke;
    }
    if (@sizeOf(Params) != params_len or @sizeOf(Returns) != returns_len)
        @compileError(symbol ++ " does not match the HCI wire sizes");

    return &struct {
        fn invoke(params: []const u8, returns: []u8) u8 {
            // The HCI packet may be unaligned. Pass typed local copies to SDC.
            var input = if (Params != void) std.mem.bytesToValue(Params, params) else {};
            // LE Enable Encryption and LE Long Term Key Request Reply carry an LTK.
            defer if (opcode == 0x2019 or opcode == 0x201a)
                std.crypto.secureZero(u8, std.mem.asBytes(&input));
            var output: Returns = undefined;
            if (Returns != void) @memset(std.mem.asBytes(&output), 0);

            const status = if (Params == void and Returns == void)
                call()
            else if (Params == void)
                call(&output)
            else if (Returns == void)
                call(&input)
            else
                call(&input, &output);

            if (Returns != void) @memcpy(returns, std.mem.asBytes(&output));
            return status;
        }
    }.invoke;
}

fn pointee(comptime T: type) type {
    return @typeInfo(if (@typeInfo(T) == .optional) @typeInfo(T).optional.child else T).pointer.child;
}

const max_return_size = 6;
pub const max_event_size = 6 + max_return_size;

/// Dispatch one command and return the length of the encoded event. Both
/// packets omit the H4 type byte. A malformed header leaves the event untouched.
pub fn dispatch(packet: []const u8, event: *[max_event_size]u8) error{InvalidPacket}!usize {
    return dispatch_with(comptime command_table(bind_sdc), packet, event);
}

fn dispatch_with(table: []const Command, packet: []const u8, event: *[max_event_size]u8) error{InvalidPacket}!usize {
    // Core v6.2 Vol 4 Part E §5.4.1.
    if (packet.len < header_size or packet[2] != packet.len - header_size)
        return error.InvalidPacket;

    const opcode = std.mem.readInt(u16, packet[0..2], .little);
    const params = packet[header_size..];
    for (table) |entry| {
        if (entry.opcode != opcode) continue;
        const handler = entry.handler orelse break;
        var return_bytes: [max_return_size]u8 = @splat(0);
        const returns = return_bytes[0..entry.returns_len];
        const status = if (params.len == entry.params_len)
            handler(params, returns)
        else
            invalid_parameters;

        if (entry.reply == .status) return encode_status(event, opcode, status);
        // Vol 4 Part E §4.5.1 requires the same handle as in the command on error.
        if (status != 0 and entry.reply == .complete_with_handle and params.len >= 2)
            returns[0..2].* = params[0..2].*;
        return encode_complete(event, opcode, status, returns);
    }
    return encode_status(event, opcode, unknown_command);
}

// Core v6.2 Vol 4 Part E §7.7.14 and §7.7.15.
fn encode_complete(event: *[max_event_size]u8, opcode: u16, status: u8, returns: []const u8) usize {
    event[0..6].* = .{ 0x0e, @intCast(4 + returns.len), command_credit, 0, 0, status };
    std.mem.writeInt(u16, event[3..5], opcode, .little);
    @memcpy(event[6..][0..returns.len], returns);
    return 6 + returns.len;
}

fn encode_status(event: *[max_event_size]u8, opcode: u16, status: u8) usize {
    event[0..6].* = .{ 0x0f, 4, status, command_credit, 0, 0 };
    std.mem.writeInt(u16, event[4..6], opcode, .little);
    return 6;
}

fn uppercase(comptime text: []const u8) [text.len]u8 {
    var result: [text.len]u8 = undefined;
    inline for (text, &result) |byte, *out| out.* = std.ascii.toUpper(byte);
    return result;
}

// Independent symbol-to-opcode fixture from nrfxlib v3.4.2 sdc_hci_cmd_*.h.
// The production binding also checks the translated SDC_HCI_OPCODE_CMD_* constants.
const nordic_opcodes = struct {
    const lc_disconnect: u16 = 0x0406;
    const cb_set_event_mask: u16 = 0x0c01;
    const cb_reset: u16 = 0x0c03;
    const ip_read_bd_addr: u16 = 0x1009;
    const le_set_event_mask: u16 = 0x2001;
    const le_read_buffer_size: u16 = 0x2002;
    const le_set_random_address: u16 = 0x2005;
    const le_set_adv_params: u16 = 0x2006;
    const le_set_adv_data: u16 = 0x2008;
    const le_set_adv_enable: u16 = 0x200a;
    const le_set_scan_params: u16 = 0x200b;
    const le_set_scan_enable: u16 = 0x200c;
    const le_create_conn: u16 = 0x200d;
    const le_create_conn_cancel: u16 = 0x200e;
    const le_enable_encryption: u16 = 0x2019;
    const le_long_term_key_request_reply: u16 = 0x201a;
    const le_long_term_key_request_negative_reply: u16 = 0x201b;
};

fn bind_fake(comptime symbol: []const u8, comptime opcode: u16, comptime params_len: u8, comptime returns_len: u8) Handler {
    const expected = @field(nordic_opcodes, symbol["sdc_hci_cmd_".len..]);
    return &struct {
        fn invoke(params: []const u8, returns: []u8) u8 {
            std.testing.expectEqual(expected, opcode) catch @panic("wrong Nordic HCI symbol");
            std.testing.expectEqual(params_len, params.len) catch @panic("wrong fake input length");
            std.testing.expectEqual(returns_len, returns.len) catch @panic("wrong fake output length");
            if ((opcode == 0x201a or opcode == 0x201b) and params[0] == 0xab) {
                returns[0..2].* = .{ 0x11, 0x02 };
                return 0x02;
            }
            for (params, 0..) |byte, i|
                std.testing.expectEqual(@as(u8, @truncate(opcode + i)), byte) catch @panic("wrong fake input bytes");
            for (returns, 0..) |*byte, i| byte.* = @truncate(opcode + i);
            return if (opcode == 0x2019) 0x0c else 0;
        }
    }.invoke;
}

const fake_table = command_table(bind_fake);

pub fn dispatch_for_test(packet: []const u8, event: *[max_event_size]u8) error{InvalidPacket}!usize {
    return dispatch_with(fake_table, packet, event);
}

test "hci_command: failed LTK replies echo the input handle instead of the SDC output" {
    for ([_]u16{ 0x201a, 0x201b }, [_]u8{ 18, 2 }) |opcode, size| {
        var packet = test_packet(opcode, size);
        packet[3..5].* = .{ 0xab, 0x03 };
        var event: [max_event_size]u8 = undefined;
        const len = try dispatch_for_test(packet[0 .. header_size + @as(usize, size)], &event);
        try std.testing.expectEqualSlices(u8, &.{ 0x0e, 6, 1, @truncate(opcode), 0x20, 0x02, 0xab, 0x03 }, event[0..len]);
    }
}

fn test_packet(opcode: u16, params_len: u8) [header_size + 255]u8 {
    var packet: [header_size + 255]u8 = undefined;
    std.mem.writeInt(u16, packet[0..2], opcode, .little);
    packet[2] = params_len;
    for (packet[header_size..][0..params_len], 0..) |*byte, i| byte.* = @truncate(opcode + i);
    return packet;
}

test "hci_command: header length disagrees with the packet" {
    var event: [max_event_size]u8 = @splat(0xa5);
    const packet = [_]u8{ 0x03, 0x0c, 1 };
    for (0..packet.len + 1) |n|
        try std.testing.expectError(error.InvalidPacket, dispatch_with(fake_table, packet[0..n], &event));
    try std.testing.expectError(error.InvalidPacket, dispatch_with(fake_table, &.{ 0x03, 0x0c, 0, 0 }, &event));
    try std.testing.expectEqual(@as([max_event_size]u8, @splat(0xa5)), event);
}

test "hci_command: wrong parameter length for every table opcode" {
    for (fake_table) |entry| {
        // An accidental SDC call fails the fake's input length check.
        for (0..256) |n| {
            if (n == entry.params_len) continue;
            const packet = test_packet(entry.opcode, @intCast(n));
            var event: [max_event_size]u8 = undefined;
            const len = try dispatch_with(fake_table, packet[0 .. header_size + n], &event);
            const lo: u8 = @truncate(entry.opcode);
            const hi: u8 = @truncate(entry.opcode >> 8);
            const expected: []const u8 = switch (entry.reply) {
                .unknown => &.{ 0x0f, 4, 0x01, 1, lo, hi },
                .status => &.{ 0x0f, 4, 0x12, 1, lo, hi },
                .complete => switch (entry.opcode) {
                    0x1009 => &.{ 0x0e, 10, 1, lo, hi, 0x12, 0, 0, 0, 0, 0, 0 },
                    0x2002 => &.{ 0x0e, 7, 1, lo, hi, 0x12, 0, 0, 0 },
                    else => &.{ 0x0e, 4, 1, lo, hi, 0x12 },
                },
                .complete_with_handle => if (n < 2)
                    &.{ 0x0e, 6, 1, lo, hi, 0x12, 0, 0 }
                else
                    &.{ 0x0e, 6, 1, lo, hi, 0x12, lo, lo + 1 },
            };
            try std.testing.expectEqualSlices(u8, expected, event[0..len]);
        }
    }
}

test "hci_command: command complete layout per opcode" {
    // Expected wire lengths independent of the dispatch table and C translation.
    const Case = struct { opcode: u16, input: u8, output: u8 = 0 };
    for ([_]Case{
        .{ .opcode = 0x0c01, .input = 8 },
        .{ .opcode = 0x0c03, .input = 0 },
        .{ .opcode = 0x1009, .input = 0, .output = 6 },
        .{ .opcode = 0x2001, .input = 8 },
        .{ .opcode = 0x2002, .input = 0, .output = 3 },
        .{ .opcode = 0x2005, .input = 6 },
        .{ .opcode = 0x2006, .input = 15 },
        .{ .opcode = 0x2008, .input = 32 },
        .{ .opcode = 0x200a, .input = 1 },
        .{ .opcode = 0x200b, .input = 7 },
        .{ .opcode = 0x200c, .input = 2 },
        .{ .opcode = 0x200e, .input = 0 },
        .{ .opcode = 0x201a, .input = 18, .output = 2 },
        .{ .opcode = 0x201b, .input = 2, .output = 2 },
    }) |case| {
        const packet = test_packet(case.opcode, case.input);
        var event: [max_event_size]u8 = undefined;
        const len = try dispatch_with(fake_table, packet[0 .. header_size + @as(usize, case.input)], &event);
        const lo: u8 = @truncate(case.opcode);
        const hi: u8 = @truncate(case.opcode >> 8);
        try std.testing.expectEqual(6 + @as(usize, case.output), len);
        try std.testing.expectEqualSlices(u8, &.{ 0x0e, 4 + case.output, 1, lo, hi, 0 }, event[0..6]);
        for (event[6..len], 0..) |byte, i| try std.testing.expectEqual(lo + @as(u8, @intCast(i)), byte);
    }
}

test "hci_command: disconnect, create connection and enable encryption get command status" {
    const opcodes = [_]u16{ 0x0406, 0x200d, 0x2019 };
    const lengths = [_]u8{ 3, 25, 28 };
    const expected = [_][6]u8{
        .{ 0x0f, 4, 0, 1, 0x06, 0x04 },
        .{ 0x0f, 4, 0, 1, 0x0d, 0x20 },
        .{ 0x0f, 4, 0x0c, 1, 0x19, 0x20 },
    };
    for (opcodes, lengths, expected) |opcode, params_len, reply| {
        const packet = test_packet(opcode, params_len);
        var event: [max_event_size]u8 = undefined;
        const len = try dispatch_with(fake_table, packet[0 .. header_size + @as(usize, params_len)], &event);
        try std.testing.expectEqualSlices(u8, &reply, event[0..len]);
    }
}

test "hci_command: unknown opcode" {
    var event: [max_event_size]u8 = undefined;
    const len = try dispatch_with(fake_table, &.{ 0x05, 0x10, 0 }, &event);
    try std.testing.expectEqualSlices(u8, &.{ 0x0f, 4, 0x01, 1, 0x05, 0x10 }, event[0..len]);
    const other_len = try dispatch_with(fake_table, &.{ 0xff, 0xff, 1, 0x42 }, &event);
    try std.testing.expectEqualSlices(u8, &.{ 0x0f, 4, 0x01, 1, 0xff, 0xff }, event[0..other_len]);
}

test "hci_command: every host opcode is in the table" {
    const source = @embedFile("ble_host_source");
    var tokenizer = std.zig.Tokenizer.init(source);
    var count: usize = 0;
    var previous: std.zig.Token.Tag = .invalid;
    while (true) {
        const token = tokenizer.next();
        if (token.tag == .eof) break;
        if (previous == .period and token.tag == .identifier and
            std.mem.eql(u8, source[token.loc.start..token.loc.end], "command") and tokenizer.next().tag == .l_paren)
        {
            const arg = tokenizer.next();
            try std.testing.expectEqual(.number_literal, arg.tag);
            const opcode = try std.fmt.parseInt(u16, source[arg.loc.start..arg.loc.end], 0);
            try std.testing.expectEqual(.comma, tokenizer.next().tag);
            for (fake_table) |entry| {
                if (entry.opcode == opcode) break;
            } else {
                std.debug.print("Missing host opcode 0x{x:0>4}\n", .{opcode});
                return error.MissingHostOpcode;
            }
            count += 1;
        }
        previous = token.tag;
    }
    try std.testing.expect(count > 0);
}
