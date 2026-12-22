//! ZCL revision 8 (07-5123-08) global commands this layer builds or parses,
//! section 2.5. Record layouts cross-checked against zigpy 2.5.2
//! (`zigpy/zcl/foundation.py`: ReadAttributeRecord, WriteAttributesResponse,
//! ConfigureReportingResponseRecord, GeneralCommand). Iterators borrow the
//! caller's payload and never copy it.
const std = @import("std");
const zcl = @import("../zcl.zig");
const codec = @import("codec.zig");

pub const Error = codec.Error;

pub const Command = enum(u8) {
    read_attributes = 0x00,
    read_attributes_response = 0x01,
    write_attributes = 0x02,
    write_attributes_undivided = 0x03,
    write_attributes_response = 0x04,
    write_attributes_no_response = 0x05,
    configure_reporting = 0x06,
    configure_reporting_response = 0x07,
    read_reporting_configuration = 0x08,
    read_reporting_configuration_response = 0x09,
    report_attributes = 0x0a,
    default_response = 0x0b,
    _,
};

pub const DefaultResponse = struct {
    command: u8,
    status: zcl.Status,

    pub fn encode(self: DefaultResponse, out: []u8) Error!usize {
        if (out.len < 2) return error.NoSpace;
        out[0] = self.command;
        out[1] = @backingInt(self.status);
        return 2;
    }

    pub fn decode(wire: []const u8) Error!DefaultResponse {
        if (wire.len < 2) return error.Truncated;
        return .{ .command = wire[0], .status = @fromBackingInt(wire[1]) };
    }
};

/// One attribute value as it appears on the wire: identifier, type, value.
pub const AttributeValue = struct {
    id: u16,
    data_type: zcl.DataType,
    value: []const u8,

    /// Decodes the value as `T`, refusing a data type other than `kind`.
    pub fn as(self: AttributeValue, comptime kind: zcl.DataType, comptime T: type) Error!T {
        if (self.data_type != kind) return error.InvalidValue;
        return (try codec.decode_value(kind, T, self.value)).value;
    }
};

fn read_typed_value(wire: []const u8, offset: *usize) Error!struct { zcl.DataType, []const u8 } {
    if (wire.len - offset.* < 1) return error.Truncated;
    const kind: zcl.DataType = @fromBackingInt(wire[offset.*]);
    offset.* += 1;
    const size = try codec.value_len(kind, wire[offset.*..]);
    const value = wire[offset.*..][0..size];
    offset.* += size;
    return .{ kind, value };
}

fn read_u16(wire: []const u8, offset: *usize) Error!u16 {
    if (wire.len - offset.* < 2) return error.Truncated;
    const value = std.mem.readInt(u16, wire[offset.*..][0..2], .little);
    offset.* += 2;
    return value;
}

/// Report Attributes (2.5.11): records of identifier, data type, value.
pub const ReportIterator = struct {
    wire: []const u8,
    offset: usize = 0,

    pub fn next(self: *ReportIterator) Error!?AttributeValue {
        if (self.offset == self.wire.len) return null;
        const id = try read_u16(self.wire, &self.offset);
        const kind, const value = try read_typed_value(self.wire, &self.offset);
        return .{ .id = id, .data_type = kind, .value = value };
    }
};

pub fn encode_report_record(id: u16, comptime kind: zcl.DataType, value: anytype, out: []u8) Error!usize {
    if (out.len < 3) return error.NoSpace;
    std.mem.writeInt(u16, out[0..2], id, .little);
    out[2] = @backingInt(kind);
    return 3 + try codec.encode_value(kind, value, out[3..]);
}

/// Read Attributes Response (2.5.2): identifier, status, then type and value
/// only when the status is SUCCESS.
pub const ReadRecord = struct {
    id: u16,
    status: zcl.Status,
    value: ?AttributeValue,
};

pub const ReadResponseIterator = struct {
    wire: []const u8,
    offset: usize = 0,

    pub fn next(self: *ReadResponseIterator) Error!?ReadRecord {
        if (self.offset == self.wire.len) return null;
        const id = try read_u16(self.wire, &self.offset);
        if (self.wire.len - self.offset < 1) return error.Truncated;
        const status: zcl.Status = @fromBackingInt(self.wire[self.offset]);
        self.offset += 1;
        if (status != .success) return .{ .id = id, .status = status, .value = null };
        const kind, const value = try read_typed_value(self.wire, &self.offset);
        return .{ .id = id, .status = status, .value = .{ .id = id, .data_type = kind, .value = value } };
    }
};

pub fn encode_read_record(id: u16, comptime kind: zcl.DataType, value: anytype, out: []u8) Error!usize {
    if (out.len < 4) return error.NoSpace;
    std.mem.writeInt(u16, out[0..2], id, .little);
    out[2] = @backingInt(zcl.Status.success);
    out[3] = @backingInt(kind);
    return 4 + try codec.encode_value(kind, value, out[4..]);
}

pub fn encode_read_failure(id: u16, status: zcl.Status, out: []u8) Error!usize {
    if (status == .success) return error.InvalidValue;
    if (out.len < 3) return error.NoSpace;
    std.mem.writeInt(u16, out[0..2], id, .little);
    out[2] = @backingInt(status);
    return 3;
}

/// Write Attributes Response (2.5.5): a single SUCCESS status when every
/// write succeeded, else one (status, identifier) record per failed write.
pub const WriteRecord = struct {
    status: zcl.Status,
    id: ?u16,
};

pub const WriteResponseIterator = struct {
    wire: []const u8,
    offset: usize = 0,

    pub fn next(self: *WriteResponseIterator) Error!?WriteRecord {
        if (self.offset == self.wire.len) return null;
        const status: zcl.Status = @fromBackingInt(self.wire[self.offset]);
        self.offset += 1;
        if (status == .success) return .{ .status = status, .id = null };
        return .{ .status = status, .id = try read_u16(self.wire, &self.offset) };
    }
};

/// Configure Reporting Response (2.5.8): a single SUCCESS status, else one
/// (status, direction, identifier) record per failed configuration.
pub const ConfigureRecord = struct {
    status: zcl.Status,
    direction: ?u8,
    id: ?u16,
};

pub const ConfigureResponseIterator = struct {
    wire: []const u8,
    offset: usize = 0,

    pub fn next(self: *ConfigureResponseIterator) Error!?ConfigureRecord {
        if (self.offset == self.wire.len) return null;
        const status: zcl.Status = @fromBackingInt(self.wire[self.offset]);
        self.offset += 1;
        if (status == .success) return .{ .status = status, .direction = null, .id = null };
        if (self.wire.len - self.offset < 1) return error.Truncated;
        const direction = self.wire[self.offset];
        self.offset += 1;
        return .{ .status = status, .direction = direction, .id = try read_u16(self.wire, &self.offset) };
    }
};

test "default response round trips and refuses truncation" {
    var out: [2]u8 = undefined;
    const size = try (DefaultResponse{ .command = 0x02, .status = .unsupported_cluster_command }).encode(&out);
    try std.testing.expectEqualSlices(u8, &.{ 0x02, 0x81 }, out[0..size]);
    const decoded = try DefaultResponse.decode(&out);
    try std.testing.expectEqual(zcl.Status.unsupported_cluster_command, decoded.status);
    try std.testing.expectError(error.Truncated, DefaultResponse.decode(out[0..1]));
    try std.testing.expectError(error.NoSpace, (DefaultResponse{ .command = 0, .status = .success }).encode(out[0..1]));
}

test "report attributes records walk typed values and refuse truncation" {
    var out: [32]u8 = undefined;
    var len = try encode_report_record(0x0000, .int16, @as(i16, -12), &out);
    len += try encode_report_record(0x0005, .string, zcl.String(8).init("ab"), out[len..]);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0x29, 0xf4, 0xff, 5, 0, 0x42, 2, 'a', 'b' }, out[0..len]);
    var it: ReportIterator = .{ .wire = out[0..len] };
    const first = (try it.next()).?;
    try std.testing.expectEqual(@as(i16, -12), try first.as(.int16, i16));
    try std.testing.expectError(error.InvalidValue, first.as(.uint16, u16));
    const second = (try it.next()).?;
    try std.testing.expectEqual(@as(u16, 5), second.id);
    try std.testing.expectEqualSlices(u8, "ab", (try second.as(.string, zcl.String(8))).data[0..2]);
    try std.testing.expectEqual(null, try it.next());
    for (1..len) |cut| {
        var short: ReportIterator = .{ .wire = out[0..cut] };
        const outcome = blk: {
            while (short.next() catch |err| break :blk err) |_| {}
            break :blk error.Complete;
        };
        // A cut at a record boundary ends cleanly; any other cut is truncated.
        if (cut == 5) try std.testing.expectEqual(error.Complete, outcome) else try std.testing.expectEqual(error.Truncated, outcome);
    }
}

test "read attributes response carries values only for SUCCESS records" {
    var out: [16]u8 = undefined;
    var len = try encode_read_record(0x0000, .boolean, true, &out);
    len += try encode_read_failure(0x4003, .unsupported_attribute, out[len..]);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0x10, 1, 0x03, 0x40, 0x86 }, out[0..len]);
    var it: ReadResponseIterator = .{ .wire = out[0..len] };
    try std.testing.expect(try (try it.next()).?.value.?.as(.boolean, bool));
    const failed = (try it.next()).?;
    try std.testing.expectEqual(zcl.Status.unsupported_attribute, failed.status);
    try std.testing.expectEqual(null, failed.value);
    try std.testing.expectEqual(null, try it.next());
    try std.testing.expectError(error.InvalidValue, encode_read_failure(0, .success, &out));
    var bad: ReadResponseIterator = .{ .wire = &.{ 0, 0, 0, 0x42, 0xff } };
    try std.testing.expectError(error.InvalidValue, (try bad.next()).?.value.?.as(.string, zcl.String(1)));
    var cut: ReadResponseIterator = .{ .wire = &.{ 0, 0 } };
    try std.testing.expectError(error.Truncated, cut.next());
}

test "write and configure responses use the single SUCCESS form or failure records" {
    var ok: WriteResponseIterator = .{ .wire = &.{0} };
    try std.testing.expectEqualDeep(WriteRecord{ .status = .success, .id = null }, (try ok.next()).?);
    try std.testing.expectEqual(null, try ok.next());
    var failed: WriteResponseIterator = .{ .wire = &.{ 0x88, 0x01, 0x00, 0x87, 0x02 } };
    try std.testing.expectEqualDeep(WriteRecord{ .status = .read_only, .id = 1 }, (try failed.next()).?);
    try std.testing.expectError(error.Truncated, failed.next());

    var configured: ConfigureResponseIterator = .{ .wire = &.{0} };
    try std.testing.expectEqualDeep(ConfigureRecord{ .status = .success, .direction = null, .id = null }, (try configured.next()).?);
    var refused: ConfigureResponseIterator = .{ .wire = &.{ 0x8c, 0x00, 0x00, 0x00, 0x86 } };
    try std.testing.expectEqualDeep(ConfigureRecord{ .status = .unreportable_attribute, .direction = 0, .id = 0 }, (try refused.next()).?);
    try std.testing.expectError(error.Truncated, refused.next());
}

test "invalid string sentinels preserve following report and read records" {
    inline for (.{ zcl.DataType.string, zcl.DataType.octstr, zcl.DataType.string16, zcl.DataType.octstr16 }) |kind| {
        const long = kind == .string16 or kind == .octstr16;
        var wire = [_]u8{ 0, 0, @backingInt(kind), 255, 255, 1, 0, 0x10, 1 };
        if (!long) @memmove(wire[4..8], wire[5..9]);
        var reports: ReportIterator = .{ .wire = wire[0..if (long) 9 else 8] };
        const invalid = (try reports.next()).?;
        try std.testing.expectEqual(@as(usize, if (long) 2 else 1), invalid.value.len);
        try std.testing.expect(try (try reports.next()).?.as(.boolean, bool));
        var read_wire: [11]u8 = undefined;
        @memcpy(read_wire[0..2], wire[0..2]);
        read_wire[2] = 0;
        const first_len: usize = if (long) 5 else 4;
        @memcpy(read_wire[3..][0 .. first_len - 2], wire[2..first_len]);
        @memcpy(read_wire[first_len + 1 ..][0..3], &[_]u8{ 1, 0, 0x86 });
        var reads: ReadResponseIterator = .{ .wire = read_wire[0 .. first_len + 4] };
        _ = try reads.next();
        try std.testing.expectEqual(zcl.Status.unsupported_attribute, (try reads.next()).?.status);
    }
}
