//! ZCL revision 8 (07-5123-08), general frame format, section 2.4.1.
//! Buffers belong to the caller; decoding never retains or allocates storage.
const std = @import("std");

pub const Error = error{ Truncated, InvalidValue, NoSpace };
pub const FrameType = enum(u2) { global = 0, cluster = 1 };
pub const Direction = enum(u1) { to_server, to_client };

pub const Header = struct {
    frame_type: FrameType,
    manufacturer: ?u16 = null,
    direction: Direction = .to_server,
    disable_default_response: bool = false,
    tsn: u8,
    command: u8,

    pub fn wire_len(self: Header) usize {
        return if (self.manufacturer != null) 5 else 3;
    }
};

pub const Frame = struct {
    header: Header,
    payload: []const u8,
};

/// Reserved frame-control bits are transmitted as zero.
pub fn encode_header(header: Header, out: []u8) Error!usize {
    const size = header.wire_len();
    if (out.len < size) return error.NoSpace;
    out[0] = @as(u8, @backingInt(header.frame_type)) |
        (if (header.manufacturer != null) @as(u8, 4) else 0) |
        (@as(u8, @backingInt(header.direction)) << 3) |
        (if (header.disable_default_response) @as(u8, 16) else 0);
    var offset: usize = 1;
    if (header.manufacturer) |code| {
        std.mem.writeInt(u16, out[1..3], code, .little);
        offset = 3;
    }
    out[offset] = header.tsn;
    out[offset + 1] = header.command;
    return size;
}

/// Reserved frame-control bits are ignored on receipt. Reserved frame types
/// cannot be interpreted as either a foundation or a cluster command.
pub fn decode_frame(wire: []const u8) Error!Frame {
    if (wire.len == 0) return error.Truncated;
    const frame_type: FrameType = switch (wire[0] & 3) {
        0 => .global,
        1 => .cluster,
        else => return error.InvalidValue,
    };
    const manufactured = wire[0] & 4 != 0;
    const size: usize = if (manufactured) 5 else 3;
    if (wire.len < size) return error.Truncated;
    return .{
        .header = .{
            .frame_type = frame_type,
            .manufacturer = if (manufactured) std.mem.readInt(u16, wire[1..3], .little) else null,
            .direction = @fromBackingInt(@intCast((wire[0] >> 3) & 1)),
            .disable_default_response = wire[0] & 16 != 0,
            .tsn = wire[size - 2],
            .command = wire[size - 1],
        },
        .payload = wire[size..],
    };
}

test "standard and manufacturer-specific frame headers use specification encodings" {
    var buffer: [5]u8 = undefined;
    const standard: Header = .{ .frame_type = .global, .tsn = 0x7a, .command = 0x0b };
    try std.testing.expectEqual(@as(usize, 3), try encode_header(standard, &buffer));
    try std.testing.expectEqualSlices(u8, &.{ 0, 0x7a, 0x0b }, buffer[0..3]);
    const custom: Header = .{
        .frame_type = .cluster,
        .manufacturer = 0x1234,
        .direction = .to_client,
        .disable_default_response = true,
        .tsn = 0x56,
        .command = 0x78,
    };
    try std.testing.expectEqual(@as(usize, 5), try encode_header(custom, &buffer));
    try std.testing.expectEqualSlices(u8, &.{ 0x1d, 0x34, 0x12, 0x56, 0x78 }, &buffer);
    const frame = try decode_frame(&buffer);
    try std.testing.expectEqualDeep(custom, frame.header);
    try std.testing.expectEqual(@as(usize, 0), frame.payload.len);
    for (0..buffer.len) |len| {
        try std.testing.expectError(error.Truncated, decode_frame(buffer[0..len]));
        try std.testing.expectError(error.NoSpace, encode_header(custom, buffer[0..len]));
    }
    buffer[0] = 2;
    try std.testing.expectError(error.InvalidValue, decode_frame(&buffer));
    buffer[0] = 3;
    try std.testing.expectError(error.InvalidValue, decode_frame(&buffer));
}

test "payload is borrowed and reserved control bits are ignored" {
    const wire = [_]u8{ 0xe8, 0xab, 0x0a, 1, 2, 3 };
    const frame = try decode_frame(&wire);
    try std.testing.expectEqual(Direction.to_client, frame.header.direction);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3 }, frame.payload);
    try std.testing.expect(frame.payload.ptr == wire[3..].ptr);
    for (0..3) |len| try std.testing.expectError(error.Truncated, decode_frame(wire[0..len]));
}

const zcl = @import("../zcl.zig");

/// Check the Zig representation against table 5 before generating a codec.
pub fn validate_type(comptime kind: zcl.DataType, comptime T: type) void {
    const id = @backingInt(kind);
    const info = @typeInfo(T);
    if (id >= 0x18 and id <= 0x2f) {
        const bits = (@as(usize, id & 7) + 1) * 8;
        if (info == .int) {
            const sign: std.builtin.Signedness = if (id >= 0x28) .signed else .unsigned;
            if (info.int.bits == bits and info.int.signedness == sign) return;
        }
        if (id < 0x20 and info == .@"struct") {
            if (info.@"struct".layout == .@"packed" and @bitSizeOf(T) == bits) return;
        }
    } else switch (kind) {
        .boolean => if (T == bool) return,
        .enum8, .enum16 => {
            if (info == .@"enum" and info.@"enum".mode == .nonexhaustive and
                info.@"enum".tag_type == (if (kind == .enum8) u8 else u16)) return;
        },
        .semi => if (T == f16) return,
        .single => if (T == f32) return,
        .double => if (T == f64) return,
        .octstr, .string, .octstr16, .string16 => {
            if (info == .@"struct" and @hasDecl(T, "max_len")) {
                if (T == zcl.Bytes(T.max_len) and
                    (id >= 0x43 or T.max_len <= 254)) return;
            }
        },
        .utc => if (T == zcl.Utc) return,
        .cluster_id, .attribute_id => if (T == u16) return,
        .eui64 => if (T == u64) return,
        .key128 => if (T == [16]u8) return,
        else => {},
    }
    @compileError("unsupported ZCL data type or incompatible Zig representation");
}

pub fn max_value_len(comptime kind: zcl.DataType, comptime T: type) usize {
    validate_type(kind, T);
    return switch (kind) {
        .octstr, .string => 1 + T.max_len,
        .octstr16, .string16 => 2 + T.max_len,
        .boolean => 1,
        else => @bitSizeOf(T) / 8,
    };
}

/// Returns the octets written; a short output is rejected before any write.
pub fn encode_value(comptime kind: zcl.DataType, value: anytype, out: []u8) Error!usize {
    const T = @TypeOf(value);
    comptime validate_type(kind, T);
    switch (kind) {
        .octstr, .string, .octstr16, .string16 => {
            const prefix: usize = if (kind == .octstr or kind == .string) 1 else 2;
            if (value.len > T.max_len) return error.InvalidValue;
            if (out.len < prefix + value.len) return error.NoSpace;
            if (prefix == 1) out[0] = @intCast(value.len) else std.mem.writeInt(u16, out[0..2], @intCast(value.len), .little);
            @memcpy(out[prefix..][0..value.len], value.data[0..value.len]);
            return prefix + value.len;
        },
        .boolean => {
            if (out.len < 1) return error.NoSpace;
            out[0] = @intFromBool(value);
            return 1;
        },
        .key128 => {
            if (out.len < 16) return error.NoSpace;
            @memcpy(out[0..16], &value);
            return 16;
        },
        else => {
            const size = comptime max_value_len(kind, T);
            if (out.len < size) return error.NoSpace;
            const U = @Int(.unsigned, size * 8);
            const bits: U = switch (@typeInfo(T)) {
                .@"enum" => @backingInt(value),
                else => @bitCast(value),
            };
            std.mem.writeInt(U, out[0..size], bits, .little);
            return size;
        },
    }
}

pub fn Decoded(comptime T: type) type {
    return struct { value: T, consumed: usize };
}

/// Decodes one value from a sequence, leaving any following fields untouched.
pub fn decode_value(comptime kind: zcl.DataType, comptime T: type, wire: []const u8) Error!Decoded(T) {
    comptime validate_type(kind, T);
    switch (kind) {
        .octstr, .string, .octstr16, .string16 => {
            const prefix: usize = if (kind == .octstr or kind == .string) 1 else 2;
            if (wire.len < prefix) return error.Truncated;
            const len: usize = if (prefix == 1) wire[0] else std.mem.readInt(u16, wire[0..2], .little);
            if (len == (if (prefix == 1) @as(usize, 255) else 65535) or len > T.max_len) return error.InvalidValue;
            if (wire.len - prefix < len) return error.Truncated;
            return .{ .value = try T.from_slice(wire[prefix..][0..len]), .consumed = prefix + len };
        },
        .boolean => {
            if (wire.len < 1) return error.Truncated;
            if (wire[0] > 1) return error.InvalidValue;
            return .{ .value = wire[0] == 1, .consumed = 1 };
        },
        .key128 => {
            if (wire.len < 16) return error.Truncated;
            return .{ .value = wire[0..16].*, .consumed = 16 };
        },
        else => {
            const size = comptime max_value_len(kind, T);
            if (wire.len < size) return error.Truncated;
            const U = @Int(.unsigned, size * 8);
            const bits = std.mem.readInt(U, wire[0..size], .little);
            const value: T = switch (@typeInfo(T)) {
                .@"enum" => @fromBackingInt(bits),
                else => @bitCast(bits),
            };
            return .{ .value = value, .consumed = size };
        },
    }
}

test "integer codecs cover every width and signedness, including truncated input" {
    inline for (0..8) |i| {
        inline for (.{ 0x18, 0x20, 0x28 }) |base| {
            const kind: zcl.DataType = @fromBackingInt(@as(u8, base + i));
            const T = @Int(if (base == 0x28) .signed else .unsigned, (i + 1) * 8);
            const value: T = if (base == 0x28) -2 else 0x56;
            var out: [8]u8 = undefined;
            const size = try encode_value(kind, value, &out);
            try std.testing.expectEqual(@as(usize, i + 1), size);
            try std.testing.expectEqual(@as(u8, if (base == 0x28) 0xfe else 0x56), out[0]);
            for (out[1..size]) |byte| try std.testing.expectEqual(@as(u8, if (base == 0x28) 255 else 0), byte);
            try std.testing.expectEqual(value, (try decode_value(kind, T, out[0..size])).value);
            for (0..size) |len| {
                try std.testing.expectError(error.Truncated, decode_value(kind, T, out[0..len]));
                try std.testing.expectError(error.NoSpace, encode_value(kind, value, out[0..len]));
            }
        }
    }
}

test "strings reject invalid lengths and truncation" {
    inline for (.{ zcl.DataType.octstr, .string, .octstr16, .string16 }) |kind| {
        const T = zcl.String(4);
        var out: [6]u8 = undefined;
        const size = try encode_value(kind, T.init("test"), &out);
        const decoded = try decode_value(kind, T, out[0..size]);
        try std.testing.expectEqualSlices(u8, "test", decoded.value.data[0..decoded.value.len]);
        for (0..size) |len| try std.testing.expectError(error.Truncated, decode_value(kind, T, out[0..len]));
        try std.testing.expectError(error.InvalidValue, decode_value(kind, T, &.{ 255, 255 }));
        try std.testing.expectError(error.InvalidValue, decode_value(kind, T, &.{ 5, 0 }));
    }
}

test "remaining table 5 representations round trip" {
    inline for (.{ zcl.DataType.boolean, .enum8, .enum16, .semi, .single, .double, .utc, .cluster_id, .attribute_id, .eui64, .key128, .map8 }) |kind| {
        const T = switch (kind) {
            .boolean => bool,
            .enum8 => enum(u8) { _ },
            .enum16 => enum(u16) { _ },
            .semi => f16,
            .single => f32,
            .double => f64,
            .utc => zcl.Utc,
            .cluster_id, .attribute_id => u16,
            .eui64 => u64,
            .key128 => [16]u8,
            .map8 => packed struct(u8) { bits: u8 },
            else => unreachable,
        };
        const value: T = switch (@typeInfo(T)) {
            .bool => true,
            .@"enum" => @fromBackingInt(0x7f),
            .float => 1.5,
            .int => 0x1234,
            .array => @splat(0x7f),
            .@"struct" => .{ .bits = 0x7f },
            else => unreachable,
        };
        var out: [16]u8 = undefined;
        const size = try encode_value(kind, value, &out);
        try std.testing.expectEqualDeep(value, (try decode_value(kind, T, out[0..size])).value);
        for (0..size) |len| try std.testing.expectError(error.Truncated, decode_value(kind, T, out[0..len]));
    }
    try std.testing.expectError(error.InvalidValue, decode_value(.boolean, bool, &.{255}));
    try std.testing.expectError(error.InvalidValue, decode_value(.boolean, bool, &.{2}));
}

/// The wire length of one value of `kind` at the start of `wire`, for walking
/// records whose types arrive at run time (Report Attributes, Read Attributes
/// Response). Types outside table 5 cannot be skipped and are refused.
pub fn value_len(kind: zcl.DataType, wire: []const u8) Error!usize {
    const id = @backingInt(kind);
    const size: usize = if (id >= 0x18 and id <= 0x2f)
        @as(usize, id & 7) + 1
    else switch (kind) {
        .boolean, .enum8 => 1,
        .enum16, .semi, .cluster_id, .attribute_id => 2,
        .single, .utc => 4,
        .double, .eui64 => 8,
        .key128 => 16,
        .octstr, .string => {
            if (wire.len < 1) return error.Truncated;
            if (wire[0] == 0xff) return 1;
            if (wire.len - 1 < wire[0]) return error.Truncated;
            return 1 + @as(usize, wire[0]);
        },
        .octstr16, .string16 => {
            if (wire.len < 2) return error.Truncated;
            const len = std.mem.readInt(u16, wire[0..2], .little);
            if (len == 0xffff) return 2;
            if (wire.len - 2 < len) return error.Truncated;
            return 2 + @as(usize, len);
        },
        else => return error.InvalidValue,
    };
    if (wire.len < size) return error.Truncated;
    return size;
}

fn Unwrapped(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .optional => |o| o.child,
        else => T,
    };
}

/// Checks a command declaration: one data type per payload field, each field
/// a table 5 representation, and optional fields only as a trailing run.
pub fn validate_command(comptime command: zcl.Command) void {
    comptime {
        const info = @typeInfo(command.Payload);
        if (info != .@"struct") @compileError("command payload must be a struct: " ++ command.name);
        const fields = info.@"struct";
        if (fields.field_names.len != command.fields.len)
            @compileError("command payload fields and data types differ in number: " ++ command.name);
        var optional = false;
        for (fields.field_types, command.fields) |T, kind| {
            const is_optional = @typeInfo(T) == .optional;
            if (optional and !is_optional) @compileError("optional payload fields must be trailing: " ++ command.name);
            optional = is_optional;
            validate_type(kind, Unwrapped(T));
        }
    }
}

/// The longest encoding of a command's payload.
pub fn max_payload_len(comptime command: zcl.Command) usize {
    return comptime blk: {
        validate_command(command);
        var total = 0;
        for (@typeInfo(command.Payload).@"struct".field_types, command.fields) |T, kind| {
            total += max_value_len(kind, Unwrapped(T));
        }
        break :blk total;
    };
}

/// Encodes a payload; a null optional field ends the payload, and a later
/// non-null field after it is refused.
pub fn encode_payload(comptime command: zcl.Command, payload: command.Payload, out: []u8) Error!usize {
    comptime validate_command(command);
    const info = @typeInfo(command.Payload).@"struct";
    var offset: usize = 0;
    var ended = false;
    inline for (info.field_names, info.field_types, command.fields) |name, T, kind| {
        const field = @field(payload, name);
        if (@typeInfo(T) == .optional) {
            if (field) |value| {
                if (ended) return error.InvalidValue;
                offset += try encode_value(kind, value, out[offset..]);
            } else ended = true;
        } else {
            offset += try encode_value(kind, field, out[offset..]);
        }
    }
    return offset;
}

/// Decodes a payload. A payload shorter than its mandatory fields is
/// `Truncated` (MALFORMED_COMMAND); absent trailing optional fields are null;
/// octets past the last field are ignored.
pub fn decode_payload(comptime command: zcl.Command, wire: []const u8) Error!command.Payload {
    comptime validate_command(command);
    const info = @typeInfo(command.Payload).@"struct";
    var payload: command.Payload = undefined;
    var offset: usize = 0;
    inline for (info.field_names, info.field_types, command.fields) |name, T, kind| {
        if (@typeInfo(T) == .optional) {
            if (offset == wire.len) {
                @field(payload, name) = null;
            } else {
                const decoded = try decode_value(kind, Unwrapped(T), wire[offset..]);
                @field(payload, name) = decoded.value;
                offset += decoded.consumed;
            }
        } else {
            const decoded = try decode_value(kind, T, wire[offset..]);
            @field(payload, name) = decoded.value;
            offset += decoded.consumed;
        }
    }
    return payload;
}

test "value_len walks every table 5 width and refuses truncated or unknown input" {
    try std.testing.expectEqual(@as(usize, 1), try value_len(.boolean, &.{1}));
    try std.testing.expectEqual(@as(usize, 3), try value_len(.uint24, &.{ 1, 2, 3, 4 }));
    try std.testing.expectEqual(@as(usize, 8), try value_len(.map64, &@as([8]u8, @splat(0))));
    try std.testing.expectEqual(@as(usize, 2), try value_len(.semi, &.{ 0, 0 }));
    try std.testing.expectEqual(@as(usize, 16), try value_len(.key128, &@as([16]u8, @splat(0))));
    try std.testing.expectEqual(@as(usize, 3), try value_len(.string, &.{ 2, 'a', 'b' }));
    try std.testing.expectEqual(@as(usize, 4), try value_len(.octstr16, &.{ 2, 0, 'a', 'b' }));
    try std.testing.expectError(error.Truncated, value_len(.string, &.{ 3, 'a', 'b' }));
    try std.testing.expectEqual(@as(usize, 1), try value_len(.string, &.{0xff}));
    try std.testing.expectEqual(@as(usize, 2), try value_len(.string16, &.{ 0xff, 0xff }));
    try std.testing.expectError(error.Truncated, value_len(.uint32, &.{ 1, 2, 3 }));
    try std.testing.expectError(error.Truncated, value_len(.string16, &.{1}));
    try std.testing.expectError(error.InvalidValue, value_len(@fromBackingInt(0x48), &.{ 0, 0 }));
}

test "command payloads encode in order with trailing optional fields" {
    const command: zcl.Command = .{
        .cluster = 0x0008,
        .id = 0x00,
        .name = "move_to_level",
        .Payload = struct { level: u8, transition_time: u16, options_mask: ?u8 = null, options_override: ?u8 = null },
        .fields = &.{ .uint8, .uint16, .map8, .map8 },
    };
    var out: [8]u8 = undefined;
    const short = try encode_payload(command, .{ .level = 0x80, .transition_time = 0x0102 }, &out);
    try std.testing.expectEqualSlices(u8, &.{ 0x80, 0x02, 0x01 }, out[0..short]);
    const full = try encode_payload(command, .{ .level = 1, .transition_time = 2, .options_mask = 3, .options_override = 4 }, &out);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 0, 3, 4 }, out[0..full]);
    try std.testing.expectError(error.InvalidValue, encode_payload(command, .{ .level = 1, .transition_time = 2, .options_override = 4 }, &out));
    try std.testing.expectEqual(@as(usize, 5), max_payload_len(command));

    const decoded = try decode_payload(command, &.{ 0x80, 0x02, 0x01 });
    try std.testing.expectEqual(@as(u8, 0x80), decoded.level);
    try std.testing.expectEqual(@as(u16, 0x0102), decoded.transition_time);
    try std.testing.expectEqual(@as(?u8, null), decoded.options_mask);
    const extra = try decode_payload(command, &.{ 1, 2, 0, 3, 4, 0xee });
    try std.testing.expectEqual(@as(?u8, 4), extra.options_override);
    for (0..3) |len| try std.testing.expectError(error.Truncated, decode_payload(command, (&[_]u8{ 1, 2, 0 })[0..len]));
}
