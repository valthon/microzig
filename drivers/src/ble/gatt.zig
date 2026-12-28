//! Single-connection, MTU-23 ATT server. Bluetooth Core Vol 3, Part F §3.4.
//! GAP Device Name plus FFF0 / FFF1 (read, write, command) / FFF2 (notify, and
//! read once the app gives it a value).
const std = @import("std");
const wire = @import("protocol.zig");
const read16 = wire.read16;
const write16 = wire.write16;
pub const mtu = 23;
pub const value_handle = 6;
pub const notify_handle = 8;
pub const cccd_handle = 9;
pub const Permission = enum { open, encrypted, authenticated };
/// The strictest attribute permission a response discloses, kept so the host
/// can withhold the response if the link loses that security before it is
/// sent.
pub const Disclosure = struct {
    permission: Permission = .open,
    /// The request opcode and the attribute that set `permission`.
    request: u8 = 0,
    handle: u16 = 0,
    /// The Error Response (Core v5.4 Vol 3 Part F §3.4.1.1) that answers the
    /// request instead: it names the strictest protected attribute the response
    /// would have disclosed, with the code `permission_error` uses for that
    /// permission. A multi-entry response (Read By Type, Read By Group Type)
    /// may list open entries before it, which a new request would still return.
    pub fn refusal(self: Disclosure) [5]u8 {
        const code: u8 = if (self.permission == .authenticated) 0x05 else 0x0f;
        return .{ 1, self.request, @truncate(self.handle), @truncate(self.handle >> 8), code };
    }
};
/// Takes the writes to FFF1 instead of the server.
pub const WriteHandler = struct {
    context: ?*anyopaque,
    /// Called on the host task for each write that the link's security permits,
    /// with 0 to 20 bytes that are valid during the call only. It must not call
    /// back into the host. Null accepts the write. Any other result is the ATT
    /// error code for the peer: 0x80 to 0x9f for the app's own (Core v5.4 Vol 3
    /// Part F §3.4.1.1). A write without response has no reply, so its error is
    /// not sent.
    write: *const fn (context: ?*anyopaque, value: []const u8) ?u8,
};
const types = [_]u16{ 0x2800, 0x2803, 0x2a00, 0x2800, 0x2803, 0xfff1, 0x2803, 0xfff2, 0x2902 };
pub const Server = struct {
    name: [20]u8 = @splat(0),
    name_len: u8 = 0,
    value: [20]u8 = @splat(0),
    value_len: u8 = 0,
    subscribed: bool = false,
    counter: u32 = 0,
    /// With a handler the server keeps no FFF1 value, and a read returns none.
    write_handler: ?WriteHandler = null,
    /// What FFF2 reads as and notifies. Null leaves it the counter, which has
    /// no readable value.
    notify_value: [20]u8 = @splat(0),
    notify_len: ?u8 = null,
    permissions: [9]Permission = @splat(.open),
    encrypted: bool = false,
    authenticated: bool = false,
    /// What the last `respond()` returned. The host sends that response only
    /// while the link still meets `disclosure.permission`.
    disclosure: Disclosure = .{},

    pub fn init(name: []const u8) wire.Error!Server {
        if (name.len == 0 or name.len > 20) return error.InvalidName;
        var self: Server = .{};
        @memcpy(self.name[0..name.len], name);
        self.name_len = @intCast(name.len);
        return self;
    }
    /// Give FFF2 this value in place of the counter. It stays across links.
    pub fn set_notify_value(self: *Server, value: []const u8) wire.Error!void {
        if (value.len > self.notify_value.len) return error.InvalidPacket;
        @memcpy(self.notify_value[0..value.len], value);
        self.notify_len = @intCast(value.len);
    }
    pub fn disconnected(self: *Server) void {
        self.subscribed = false;
        self.counter = 0;
        self.encrypted = false;
        self.authenticated = false;
    }
    /// Core Vol 3 Part F §3.2.5: authenticated access requires both encryption
    /// and MITM authentication. Just Works never grants authenticated access.
    pub fn permission_error(self: *const Server, handle: u16) ?u8 {
        if (handle == 0 or handle > self.permissions.len) return null;
        const permission = self.permissions[handle - 1];
        if (permission == .authenticated and !self.authenticated) return 0x05;
        if (permission != .open and !self.encrypted) return 0x0f;
        return null;
    }

    fn value_of(self: *const Server, handle: u16, out: *[20]u8) ?[]const u8 {
        switch (handle) {
            1 => {
                out[0..2].* = .{ 0, 0x18 };
                return out[0..2];
            },
            2 => {
                out[0..5].* = .{ 2, 3, 0, 0, 0x2a };
                return out[0..5];
            },
            3 => return self.name[0..self.name_len],
            4 => {
                out[0..2].* = .{ 0xf0, 0xff };
                return out[0..2];
            },
            5 => {
                out[0..5].* = .{ 0x0e, value_handle, 0, 0xf1, 0xff };
                return out[0..5];
            },
            value_handle => return if (self.write_handler == null) self.value[0..self.value_len] else out[0..0],
            7 => {
                out[0..5].* = .{ if (self.notify_len == null) 0x10 else 0x12, notify_handle, 0, 0xf2, 0xff };
                return out[0..5];
            },
            notify_handle => return self.notify_value[0 .. self.notify_len orelse return null],
            cccd_handle => {
                out[0..2].* = .{ @intFromBool(self.subscribed), 0 };
                return out[0..2];
            },
            else => return null,
        }
    }
    fn disclose(self: *Server, op: u8, handle: u16) void {
        const permission = self.permissions[handle - 1];
        if (@backingInt(permission) > @backingInt(self.disclosure.permission)) {
            self.disclosure = .{ .permission = permission, .request = op, .handle = handle };
        }
    }
    fn failure(out: *[mtu]u8, op: u8, handle: u16, code: u8) []const u8 {
        out[0] = 1;
        out[1] = op;
        write16(out[2..4], handle);
        out[4] = code;
        return out[0..5];
    }

    /// Writes and subscription updates occur only after the entire PDU validates.
    /// An ATT command never has a response, including malformed commands.
    pub fn respond(self: *Server, req: []const u8, out: *[mtu]u8) []const u8 {
        self.disclosure = .{};
        if (req.len == 0) return out[0..0];
        const op = req[0];
        const handle: u16 = if (req.len >= 3) read16(req[1..3]) else 0;
        if (req.len > mtu) return if (op & 0x40 != 0) out[0..0] else failure(out, op, handle, 4);
        if (op == 0x52 or op == 0x12) {
            if (req.len < 3) return if (op == 0x52) out[0..0] else failure(out, op, handle, 4);
            if (self.permission_error(handle)) |code| return if (op == 0x52) out[0..0] else failure(out, op, handle, code);
            var code: u8 = 0;
            if (handle == value_handle) {
                if (self.write_handler) |handler| {
                    code = handler.write(handler.context, req[3..]) orelse 0;
                } else {
                    @memcpy(self.value[0 .. req.len - 3], req[3..]);
                    self.value_len = @intCast(req.len - 3);
                }
            } else if (handle == cccd_handle) {
                if (req.len != 5) code = 0x0d else if (read16(req[3..5]) > 1) code = 0x13 else {
                    self.subscribed = req[3] == 1;
                }
            } else code = if (handle == 0 or handle > types.len) 1 else 3;
            if (op == 0x52) return out[0..0];
            if (code != 0) return failure(out, op, handle, code);
            out[0] = 0x13;
            return out[0..1];
        }
        // Ignore unsupported commands; responding to a command violates ATT.
        if (op & 0x40 != 0) return out[0..0];
        if (op == 2) {
            if (req.len != 3 or handle < mtu) return failure(out, op, 0, 4);
            out[0..3].* = .{ 3, mtu, 0 };
            return out[0..3];
        }
        if (op == 0x0a or op == 0x0c) {
            if (req.len != (if (op == 0x0a) @as(usize, 3) else 5)) return failure(out, op, handle, 4);
            if (handle == 0 or handle > types.len) return failure(out, op, handle, 1);
            if (self.permission_error(handle)) |code| return failure(out, op, handle, code);
            var tmp: [20]u8 = undefined;
            const value = self.value_of(handle, &tmp) orelse return failure(out, op, handle, 2);
            const offset: usize = if (op == 0x0c) read16(req[3..5]) else 0;
            if (offset > value.len) return failure(out, op, handle, 7);
            const len = @min(value.len - offset, mtu - 1);
            self.disclose(op, handle);
            out[0] = op + 1;
            @memcpy(out[1..][0..len], value[offset..][0..len]);
            return out[0 .. len + 1];
        }
        if (op != 4 and op != 6 and op != 8 and op != 0x10) return failure(out, op, handle, 6);
        const valid_len = switch (op) {
            4 => req.len == 5,
            6 => req.len >= 7,
            else => req.len == 7 or req.len == 21,
        };
        if (!valid_len) return failure(out, op, handle, 4);
        const end = read16(req[3..5]);
        if (handle == 0 or handle > end) return failure(out, op, handle, 1);
        if (op == 4) {
            out[0..2].* = .{ 5, 1 };
            var len: usize = 2;
            var h = handle;
            while (h <= @min(end, types.len) and len + 4 <= mtu) : (h += 1) {
                write16(out[len..], h);
                write16(out[len + 2 ..], types[h - 1]);
                len += 4;
            }
            return if (len == 2) failure(out, op, handle, 0x0a) else out[0..len];
        }
        const typ = read16(req[5..7]);
        if (op == 0x10 or op == 6) {
            if (typ != 0x2800 and typ != 0x2801) return failure(out, op, handle, if (op == 0x10) 0x10 else 0x0a);
            out[0] = op + 1;
            var len: usize = if (op == 0x10) 2 else 1;
            out[1] = 6;
            if (typ == 0x2800 and ((op == 0x10 and req.len == 7) or (op == 6 and req.len == 9))) {
                for ([_]u16{ 1, 4 }, [_]u16{ 3, 9 }, [_]u16{ 0x1800, 0xfff0 }) |start, last, uuid| {
                    if (start < handle or start > end) continue;
                    if (op == 6 and read16(req[7..9]) != uuid) continue;
                    if (self.permission_error(start)) |code| {
                        if (len == (if (op == 0x10) @as(usize, 2) else 1)) return failure(out, op, start, code);
                        break;
                    }
                    self.disclose(op, start);
                    write16(out[len..], start);
                    write16(out[len + 2 ..], last);
                    if (op == 0x10) write16(out[len + 4 ..], uuid);
                    len += if (op == 0x10) @as(usize, 6) else 4;
                }
            }
            return if (len == (if (op == 0x10) @as(usize, 2) else 1)) failure(out, op, handle, 0x0a) else out[0..len];
        }
        // Read By Type: a response contains only entries of equal value length.
        if (req.len != 7) return failure(out, op, handle, 0x0a);
        out[0] = 9;
        var len: usize = 2;
        var width: usize = 0;
        var h = handle;
        while (h <= @min(end, types.len)) : (h += 1) {
            if (types[h - 1] != typ) continue;
            if (self.permission_error(h)) |code| {
                if (len == 2) return failure(out, op, h, code);
                break;
            }
            var tmp: [20]u8 = undefined;
            const value = self.value_of(h, &tmp) orelse {
                if (len == 2) return failure(out, op, h, 2);
                break;
            };
            const count = @min(value.len, mtu - 4);
            if (width != 0 and width != count + 2) break;
            width = count + 2;
            if (len + width > mtu) break;
            self.disclose(op, h);
            write16(out[len..], h);
            @memcpy(out[len + 2 ..][0..count], value[0..count]);
            len += width;
        }
        if (len == 2) return failure(out, op, handle, 0x0a);
        out[1] = @intCast(width);
        return out[0..len];
    }
    pub fn notification(self: *Server, out: *[mtu]u8) []const u8 {
        out[0..3].* = .{ 0x1b, notify_handle, 0 };
        if (self.notify_len) |len| {
            @memcpy(out[3..][0..len], self.notify_value[0..len]);
            return out[0 .. 3 + @as(usize, len)];
        }
        self.counter +%= 1;
        std.mem.writeInt(u32, out[3..7], self.counter, .little);
        return out[0..7];
    }
};

test "ATT discovery follows actual handles and scopes service groups" {
    var server = try Server.init("MZ-C6");
    var out: [mtu]u8 = undefined;
    try std.testing.expectEqualSlices(u8, &.{ 0x11, 6, 1, 0, 3, 0, 0, 0x18, 4, 0, 9, 0, 0xf0, 0xff }, server.respond(&.{ 0x10, 1, 0, 0xff, 0xff, 0, 0x28 }, &out));
    try std.testing.expectEqualSlices(u8, &.{ 9, 7, 5, 0, 0x0e, 6, 0, 0xf1, 0xff, 7, 0, 0x10, 8, 0, 0xf2, 0xff }, server.respond(&.{ 8, 4, 0, 9, 0, 3, 0x28 }, &out));
    try std.testing.expectEqualSlices(u8, &.{ 5, 1, 9, 0, 2, 0x29 }, server.respond(&.{ 4, 9, 0, 9, 0 }, &out));
    try std.testing.expectEqualSlices(u8, &.{ 1, 4, 10, 0, 0x0a }, server.respond(&.{ 4, 10, 0, 0xff, 0xff }, &out));
}
test "ATT invalid requests do not modify values or subscription" {
    var server = try Server.init("MZ-C6");
    var out: [mtu]u8 = undefined;
    try std.testing.expectEqualSlices(u8, &.{0x13}, server.respond(&.{ 0x12, 6, 0, 1, 2 }, &out));
    try std.testing.expectEqualSlices(u8, &.{ 0x0b, 1, 2 }, server.respond(&.{ 0x0a, 6, 0 }, &out));
    try std.testing.expectEqualSlices(u8, &.{ 1, 0x12, 9, 0, 0x0d }, server.respond(&.{ 0x12, 9, 0, 1 }, &out));
    try std.testing.expect(!server.subscribed);
    try std.testing.expectEqualSlices(u8, &.{0x13}, server.respond(&.{ 0x12, 9, 0, 1, 0 }, &out));
    try std.testing.expect(server.subscribed);
    try std.testing.expectEqual(@as(usize, 0), server.respond(&.{ 0x52, 0xff, 0xff, 9 }, &out).len);
    try std.testing.expectEqualSlices(u8, &.{ 1, 0x0a, 0, 0, 1 }, server.respond(&.{ 0x0a, 0, 0 }, &out));
    try std.testing.expectEqualSlices(u8, &.{ 1, 8, 1, 0, 1 }, server.respond(&.{ 8, 1, 0, 0, 0, 3, 0x28 }, &out));
    server.disconnected();
    try std.testing.expect(!server.subscribed);
}

test "ATT writes reach the app's handler only when permitted, and its error is the reply" {
    const App = struct {
        written: [20]u8 = undefined,
        len: usize = 0,
        calls: u32 = 0,
        refuse: ?u8 = null,
        fn write(context: ?*anyopaque, value: []const u8) ?u8 {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.calls += 1;
            if (self.refuse) |code| return code;
            @memcpy(self.written[0..value.len], value);
            self.len = value.len;
            return null;
        }
    };
    var app: App = .{};
    var s = try Server.init("app");
    var out: [mtu]u8 = undefined;
    // The value of before the handler is no longer readable.
    try std.testing.expectEqualSlices(u8, &.{0x13}, s.respond(&.{ 0x12, 6, 0, 9 }, &out));
    s.write_handler = .{ .context = &app, .write = App.write };
    try std.testing.expectEqualSlices(u8, &.{0x0b}, s.respond(&.{ 0x0a, 6, 0 }, &out));
    s.permissions[value_handle - 1] = .encrypted;
    try std.testing.expectEqualSlices(u8, &.{ 1, 0x12, 6, 0, 0x0f }, s.respond(&.{ 0x12, 6, 0, 1 }, &out));
    try std.testing.expectEqual(@as(usize, 0), s.respond(&.{ 0x52, 6, 0, 1 }, &out).len);
    try std.testing.expectEqual(@as(u32, 0), app.calls);
    s.encrypted = true;
    try std.testing.expectEqualSlices(u8, &.{0x13}, s.respond(&.{ 0x12, 6, 0, 7, 8 }, &out));
    try std.testing.expectEqualSlices(u8, &.{ 7, 8 }, app.written[0..app.len]);
    // The server keeps nothing of it to read back.
    try std.testing.expectEqualSlices(u8, &.{0x0b}, s.respond(&.{ 0x0a, 6, 0 }, &out));
    app.refuse = 0x81;
    try std.testing.expectEqualSlices(u8, &.{ 1, 0x12, 6, 0, 0x81 }, s.respond(&.{ 0x12, 6, 0, 9 }, &out));
    try std.testing.expectEqual(@as(usize, 0), s.respond(&.{ 0x52, 6, 0, 9 }, &out).len);
    try std.testing.expectEqual(@as(u32, 3), app.calls);
}

test "ATT FFF2 is the counter until the app gives it a readable value" {
    var s = try Server.init("app");
    var out: [mtu]u8 = undefined;
    try std.testing.expectEqualSlices(u8, &.{ 1, 0x0a, 8, 0, 2 }, s.respond(&.{ 0x0a, 8, 0 }, &out));
    try std.testing.expectEqualSlices(u8, &.{ 0x1b, 8, 0, 1, 0, 0, 0 }, s.notification(&out));
    try s.set_notify_value(&.{ 0xaa, 0xbb });
    try std.testing.expectEqualSlices(u8, &.{ 9, 7, 7, 0, 0x12, 8, 0, 0xf2, 0xff }, s.respond(&.{ 8, 7, 0, 9, 0, 3, 0x28 }, &out));
    try std.testing.expectEqualSlices(u8, &.{ 0x0b, 0xaa, 0xbb }, s.respond(&.{ 0x0a, 8, 0 }, &out));
    try std.testing.expectEqualSlices(u8, &.{ 0x1b, 8, 0, 0xaa, 0xbb }, s.notification(&out));
    try std.testing.expectError(error.InvalidPacket, s.set_notify_value(&@as([21]u8, @splat(0))));
    s.disconnected();
    try std.testing.expectEqualSlices(u8, &.{ 0x0b, 0xaa, 0xbb }, s.respond(&.{ 0x0a, 8, 0 }, &out));
    s.permissions[notify_handle - 1] = .encrypted;
    try std.testing.expectEqualSlices(u8, &.{ 1, 0x0a, 8, 0, 0x0f }, s.respond(&.{ 0x0a, 8, 0 }, &out));
}

test "ATT encrypted and authenticated permissions cover reads, blob, by-type and writes" {
    var s = try Server.init("secure");
    var out: [mtu]u8 = undefined;
    s.permissions[value_handle - 1] = .encrypted;
    const requests = .{ &[_]u8{ 0x0a, 6, 0 }, &[_]u8{ 0x0c, 6, 0, 0, 0 }, &[_]u8{ 8, 1, 0, 9, 0, 0xf1, 0xff }, &[_]u8{ 0x12, 6, 0, 7 } };
    inline for (requests) |req| {
        try std.testing.expectEqual(@as(u8, 0x0f), s.respond(req, &out)[4]);
    }
    try std.testing.expectEqual(@as(usize, 0), s.respond(&.{ 0x52, 6, 0, 9 }, &out).len);
    try std.testing.expectEqual(@as(u8, 0), s.value_len);
    try std.testing.expectEqual(Permission.open, s.disclosure.permission);
    s.encrypted = true;
    try std.testing.expectEqual(@as(u8, 0x0b), s.respond(&.{ 0x0a, 6, 0 }, &out)[0]);
    try std.testing.expectEqualSlices(u8, &.{ 1, 0x0a, 6, 0, 0x0f }, &s.disclosure.refusal());
    // Read By Type for 0xfff1: only the value at 6 matches, and it is protected.
    try std.testing.expectEqual(@as(u8, 9), s.respond(&.{ 8, 1, 0, 9, 0, 0xf1, 0xff }, &out)[0]);
    try std.testing.expectEqualSlices(u8, &.{ 1, 8, 6, 0, 0x0f }, &s.disclosure.refusal());
    try std.testing.expectEqual(@as(u8, 0x13), s.respond(&.{ 0x12, 6, 0, 7 }, &out)[0]);
    try std.testing.expectEqual(Permission.open, s.disclosure.permission);
    s.permissions[value_handle - 1] = .authenticated;
    try std.testing.expectEqual(@as(u8, 5), s.respond(&.{ 0x0a, 6, 0 }, &out)[4]);
    s.authenticated = true;
    try std.testing.expectEqual(@as(u8, 0x0d), s.respond(&.{ 0x0c, 6, 0, 0, 0 }, &out)[0]);
    try std.testing.expectEqualSlices(u8, &.{ 1, 0x0c, 6, 0, 0x05 }, &s.disclosure.refusal());
    s.disconnected();
    try std.testing.expectEqual(@as(u8, 5), s.respond(&.{ 0x0a, 6, 0 }, &out)[4]);
}
