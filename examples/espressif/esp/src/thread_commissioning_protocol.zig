//! What the Thread commissioning example and its test peer say to each other over Bluetooth LE.
//!
//! The dataset goes to the writable characteristic in chunks that fit the smallest ATT MTU. The
//! first byte of a chunk is `first_chunk` for the first one, which then gives the dataset's length
//! in one byte, and 1, 2, … up to 127 for the ones after it. The dataset's bytes follow. Each chunk is a
//! write request, so its response says whether the chunk was taken. Only a dataset that is complete and
//! valid leaves the receiver.
const std = @import("std");

/// What the node advertises as.
pub const device_name = "MZ-THREAD";
/// The longest value a write request or a notification carries with the default ATT MTU of 23.
pub const value_len = 20;
/// `OT_OPERATIONAL_DATASET_MAX_LENGTH`.
pub const max_dataset_len = 254;
pub const first_chunk = 0x80;

pub const Refusal = error{
    /// The chunk has no header, or is longer than a value.
    InvalidLength,
    /// The chunk is not the next one of a dataset.
    OutOfSequence,
    /// The first chunk gives a length that no dataset has.
    InvalidDatasetLength,
    /// The chunk has no data, more than the dataset still needs, or too little to finish by chunk 127.
    WrongChunkLength,
    /// The bytes are not a complete active dataset.
    MalformedDataset,
    /// The node has not taken the dataset before this one yet.
    Busy,
};

/// The ATT error code of each refusal. Core v6.2 Vol 3 Part F §3.4.1.1 leaves 0x80 to 0x9f to the
/// application; 0x0d is Invalid Attribute Value Length.
pub fn att_error(refusal: Refusal) u8 {
    return switch (refusal) {
        error.InvalidLength => 0x0d,
        error.OutOfSequence => 0x80,
        error.InvalidDatasetLength => 0x81,
        error.WrongChunkLength => 0x82,
        error.MalformedDataset => 0x83,
        error.Busy => 0x84,
    };
}

pub const Dataset = struct {
    bytes: [max_dataset_len]u8 = undefined,
    len: u8 = 0,

    /// `null` when it is too long. It is not validated.
    pub fn from(source: []const u8) ?Dataset {
        if (source.len > max_dataset_len) return null;
        var dataset: Dataset = .{ .len = @intCast(source.len) };
        @memcpy(dataset.bytes[0..source.len], source);
        return dataset;
    }

    pub fn slice(self: *const Dataset) []const u8 {
        return self.bytes[0..self.len];
    }

    /// It holds the network's keys, so no copy outlives its use.
    pub fn wipe(self: *Dataset) void {
        std.crypto.secureZero(u8, &self.bytes);
        self.len = 0;
    }
};

/// Puts chunks back together. A refused chunk drops the dataset it belonged to, and the sender starts
/// again from the first chunk. So does a new connection.
pub const Receiver = struct {
    partial: Dataset = .{},
    received: usize = 0,
    next: u8 = idle,
    link: u32 = 0,

    const idle = first_chunk;

    /// `link` tells one connection from the next. Returns the dataset once its last chunk is in, and
    /// it stays valid until `reset` or the next call.
    pub fn push(self: *Receiver, link: u32, chunk: []const u8) Refusal!?*const Dataset {
        if (link != self.link) {
            self.reset();
            self.link = link;
        }
        errdefer self.reset();
        if (chunk.len == 0 or chunk.len > value_len) return error.InvalidLength;
        const data = if (chunk[0] == first_chunk) first: {
            self.reset();
            if (chunk.len < 2) return error.InvalidLength;
            if (chunk[1] == 0 or chunk[1] > max_dataset_len) return error.InvalidDatasetLength;
            self.partial.len = chunk[1];
            self.next = 0;
            break :first chunk[2..];
        } else next: {
            if (self.next == idle or chunk[0] != self.next) return error.OutOfSequence;
            break :next chunk[1..];
        };
        if (data.len == 0 or data.len > self.partial.len - self.received) return error.WrongChunkLength;
        @memcpy(self.partial.bytes[self.received..][0..data.len], data);
        self.received += data.len;
        self.next += 1;
        if (self.received < self.partial.len) {
            // The number after this one means a first chunk.
            if (self.next == first_chunk) return error.WrongChunkLength;
            return null;
        }
        self.next = idle;
        self.received = 0;
        if (!is_active_dataset(self.partial.slice())) return error.MalformedDataset;
        return &self.partial;
    }

    pub fn reset(self: *Receiver) void {
        self.partial.wipe();
        self.received = 0;
        self.next = idle;
    }
};

/// The chunks of a dataset, in the order to write them.
pub const Chunks = struct {
    dataset: []const u8,
    sent: usize = 0,
    sequence: u8 = 0,

    pub fn init(dataset: []const u8) Chunks {
        std.debug.assert(dataset.len != 0 and dataset.len <= max_dataset_len);
        return .{ .dataset = dataset };
    }

    /// The chunk is in `buffer`.
    pub fn next(self: *Chunks, buffer: *[value_len]u8) ?[]const u8 {
        const rest = self.dataset[self.sent..];
        if (rest.len == 0) return null;
        const header_len: usize = if (self.sequence == 0) 2 else 1;
        if (self.sequence == 0) {
            buffer[0..2].* = .{ first_chunk, @intCast(self.dataset.len) };
        } else buffer[0] = self.sequence;
        const data = rest[0..@min(rest.len, value_len - header_len)];
        @memcpy(buffer[header_len..][0..data.len], data);
        self.sent += data.len;
        self.sequence += 1;
        return buffer[0 .. header_len + data.len];
    }
};

/// The TLVs an active dataset needs, with the checks of OpenThread's `Dataset::IsTlvValid`.
const Tlv = enum(u8) {
    channel = 0,
    pan_id = 1,
    extended_pan_id = 2,
    network_name = 3,
    pskc = 4,
    network_key = 5,
    mesh_local_prefix = 7,
    security_policy = 12,
    active_timestamp = 14,
    channel_mask = 53,

    fn is_valid(tlv: Tlv, value: []const u8) bool {
        return switch (tlv) {
            // Channel page 0 is the 2.4 GHz band, whose channels are 11 to 26.
            .channel => value.len >= 3 and value[0] == 0 and value[1] == 0 and value[2] >= 11 and value[2] <= 26,
            .pan_id => value.len >= 2 and std.mem.readInt(u16, value[0..2], .big) != 0xffff,
            // All zeros and all ones are reserved.
            .extended_pan_id => value.len >= 8 and !std.mem.allEqual(u8, value[0..8], 0) and !std.mem.allEqual(u8, value[0..8], 0xff),
            .network_name => value.len >= 1 and value.len <= 16 and std.unicode.utf8ValidateSlice(value) and
                for (value) |byte| {
                    if (std.ascii.isControl(byte)) break false;
                } else true,
            .pskc, .network_key => value.len >= 16,
            // A mesh-local prefix is a locally assigned one (RFC 4193).
            .mesh_local_prefix => value.len >= 8 and value[0] == 0xfd,
            .security_policy => value.len >= 3,
            .active_timestamp => value.len >= 8,
            .channel_mask => has_channel(value),
        };
    }

    /// Whether a channel mask names a 2.4 GHz channel. It is a list of entries, each a channel page,
    /// the length of the mask, and the mask with channel 0 in its first bit.
    fn has_channel(entries: []const u8) bool {
        var found = false;
        var rest = entries;
        while (rest.len != 0) {
            if (rest.len < 2 or rest.len - 2 < rest[1]) return false;
            const mask = rest[2..][0..rest[1]];
            if (rest[0] == 0) {
                if (mask.len != 4) return false;
                if (std.mem.readInt(u32, mask[0..4], .big) & 0x001f_ffe0 != 0) found = true;
            }
            rest = rest[2 + mask.len ..];
        }
        return found;
    }
};

/// The TLVs that only a pending dataset has: its timestamp and its delay timer.
const pending_tlvs = [_]u8{ 51, 52 };

/// Whether `tlvs` is an active dataset that a node can attach with: every TLV is whole and there once,
/// none that a node needs is missing or has a value it cannot use, and none is a pending dataset's. OpenThread checks it again,
/// but only after Thread has stopped, and this check comes before.
pub fn is_active_dataset(tlvs: []const u8) bool {
    if (tlvs.len > max_dataset_len) return false;
    var seen: std.StaticBitSet(256) = .empty;
    var rest = tlvs;
    while (rest.len != 0) {
        // A length of 0xff starts the extended form, which no dataset has room for.
        if (rest.len < 2 or rest[1] == 0xff or rest.len - 2 < rest[1]) return false;
        const value = rest[2..][0..rest[1]];
        if (seen.isSet(rest[0]) or std.mem.findScalar(u8, &pending_tlvs, rest[0]) != null) return false;
        seen.set(rest[0]);
        if (std.enums.fromInt(Tlv, rest[0])) |tlv| if (!tlv.is_valid(value)) return false;
        rest = rest[2 + value.len ..];
    }
    return for (std.enums.values(Tlv)) |tlv| {
        if (!seen.isSet(@backingInt(tlv))) break false;
    } else true;
}

pub const State = enum(u8) {
    /// Thread is off.
    waiting,
    /// Thread is on and the node is not attached.
    joining,
    child,
    router,
    leader,

    pub fn is_attached(state: State) bool {
        return switch (state) {
            .waiting, .joining => false,
            .child, .router, .leader => true,
        };
    }
};

/// Why the last dataset did not start Thread.
pub const Failure = enum(u8) {
    none,
    /// OpenThread refused a dataset that passed the check here.
    dataset_refused,
    /// OpenThread did not start with the dataset.
    start_failed,
};

/// The value of the characteristic that is read and notified.
pub const Status = struct {
    state: State = .waiting,
    failure: Failure = .none,
    rloc16: u16 = no_rloc16,
    /// Datasets the node has taken since it started, modulo 256. A central sees from it that its own
    /// dataset is the one the rest of the value describes.
    datasets: u8 = 0,

    pub const no_rloc16 = 0xfffe;
    pub const encoded_len = 5;

    pub fn encode(self: Status) [encoded_len]u8 {
        var out: [encoded_len]u8 = undefined;
        out[0] = @backingInt(self.state);
        out[1] = @backingInt(self.failure);
        std.mem.writeInt(u16, out[2..4], self.rloc16, .little);
        out[4] = self.datasets;
        return out;
    }

    pub fn decode(value: []const u8) error{InvalidStatus}!Status {
        if (value.len != encoded_len) return error.InvalidStatus;
        return .{
            .state = std.enums.fromInt(State, value[0]) orelse return error.InvalidStatus,
            .failure = std.enums.fromInt(Failure, value[1]) orelse return error.InvalidStatus,
            .rloc16 = std.mem.readInt(u16, value[2..4], .little),
            .datasets = value[4],
        };
    }
};

/// Counts how often the node lost its network. Turning Thread off, as a new dataset does, is not a
/// loss.
pub const Attachment = struct {
    attached: bool = false,
    losses: u32 = 0,

    pub fn update(self: *Attachment, state: State) void {
        if (self.attached and state == .joining) self.losses +%= 1;
        self.attached = state.is_attached();
    }
};

const testing = std.testing;

/// Every TLV an active dataset needs, and nothing else.
const test_dataset = [_]u8{
    0x0e, 8,    0,    0,    0,    0,    0,   1,  0,  0,
    0x00, 3,    0,    0,    15,   53,   6,   0,  4,  0,
    0x1f, 0xff, 0xe0, 2,    8,    1,    2,   3,  4,  5,
    6,    7,    8,    7,    8,    0xfd, 0,   1,  2,  3,
    4,    5,    6,    5,    16,   0,    1,   2,  3,  4,
    5,    6,    7,    8,    9,    10,   11,  12, 13, 14,
    15,   3,    4,    't',  'e',  's',  't', 1,  2,  0x12,
    0x34, 4,    16,   0,    1,    2,    3,   4,  5,  6,
    7,    8,    9,    10,   11,   12,   13,  14, 15, 12,
    4,    2,    0xa0, 0xf7, 0xf8,
};

/// `test_dataset` and an unknown TLV that fills it up to `len` bytes.
fn padded(comptime len: usize) [len]u8 {
    const pad = len - test_dataset.len - 2;
    return test_dataset ++ [_]u8{ 0x7e, pad } ++ @as([pad]u8, @splat(0x55));
}

fn send(receiver: *Receiver, link: u32, dataset: []const u8) Refusal!?*const Dataset {
    var chunks: Chunks = .init(dataset);
    var buffer: [value_len]u8 = undefined;
    while (chunks.next(&buffer)) |chunk| {
        if (try receiver.push(link, chunk)) |complete| return complete;
    }
    return null;
}

test "a dataset of any length arrives whole, and only with its last chunk" {
    var receiver: Receiver = .{};
    inline for (.{ test_dataset.len, 200, max_dataset_len }) |len| {
        const dataset = if (len == test_dataset.len) test_dataset else padded(len);
        var chunks: Chunks = .init(&dataset);
        var buffer: [value_len]u8 = undefined;
        var complete: ?*const Dataset = null;
        while (chunks.next(&buffer)) |chunk| {
            try testing.expectEqual(null, complete);
            complete = try receiver.push(1, chunk);
        }
        try testing.expectEqualSlices(u8, &dataset, complete.?.slice());
    }
}

test "the same dataset can be sent again" {
    var receiver: Receiver = .{};
    for (0..3) |_| try testing.expectEqualSlices(u8, &test_dataset, (try send(&receiver, 1, &test_dataset)).?.slice());
}

test "lengths that no dataset has are refused in the first chunk" {
    var receiver: Receiver = .{};
    try testing.expectError(error.InvalidDatasetLength, receiver.push(1, &.{ first_chunk, 0, 1 }));
    try testing.expectError(error.InvalidDatasetLength, receiver.push(1, &.{ first_chunk, 255, 1 }));
    try testing.expectError(error.InvalidLength, receiver.push(1, &.{first_chunk}));
    try testing.expectError(error.InvalidLength, receiver.push(1, &.{}));
    try testing.expectError(error.InvalidLength, receiver.push(1, &@as([value_len + 1]u8, @splat(first_chunk))));
    // Nothing of them is left to continue.
    try testing.expectError(error.OutOfSequence, receiver.push(1, &.{ 1, 1 }));
}

test "a chunk that is empty or has more than the dataset needs is refused" {
    var receiver: Receiver = .{};
    try testing.expectError(error.WrongChunkLength, receiver.push(1, &.{ first_chunk, 10 }));
    try testing.expectError(error.WrongChunkLength, receiver.push(1, &.{ first_chunk, 2, 1, 2, 3 }));
    try testing.expectEqual(null, try receiver.push(1, &.{ first_chunk, 4, 1, 2, 3 }));
    try testing.expectError(error.WrongChunkLength, receiver.push(1, &.{ 1, 4, 5 }));
    try testing.expectEqual(null, try receiver.push(1, &.{ first_chunk, 4, 1, 2, 3 }));
    try testing.expectError(error.WrongChunkLength, receiver.push(1, &.{1}));
}

test "one-byte chunks end at number 127, whether or not the dataset is complete" {
    var receiver: Receiver = .{};
    for ([_]u8{ 128, 129 }) |len| {
        const dataset = padded(129);
        try testing.expectEqual(null, try receiver.push(1, &.{ first_chunk, len, dataset[0] }));
        for (1..127) |number| try testing.expectEqual(null, try receiver.push(1, &.{ @intCast(number), dataset[number] }));
        const last = receiver.push(1, &.{ 127, dataset[127] });
        // Its first 128 bytes are no whole TLVs, so the complete one is refused for its content.
        try testing.expectError(if (len == 128) error.MalformedDataset else error.WrongChunkLength, last);
        try testing.expectError(error.OutOfSequence, receiver.push(1, &.{ 1, 0 }));
    }
}

test "a chunk that is missing, repeated or out of order drops the dataset" {
    var buffers: [3][value_len]u8 = undefined;
    var chunks: Chunks = .init(&test_dataset);
    var parts: [3][]const u8 = undefined;
    for (&parts, &buffers) |*part, *buffer| part.* = chunks.next(buffer).?;
    for ([_][]const usize{ &.{ 0, 2 }, &.{ 0, 1, 1 }, &.{1}, &.{ 0, 1, 2, 1 } }) |order| {
        var receiver: Receiver = .{};
        for (order[0 .. order.len - 1]) |i| try testing.expectEqual(null, try receiver.push(1, parts[i]));
        try testing.expectError(error.OutOfSequence, receiver.push(1, parts[order[order.len - 1]]));
        // The sender starts again.
        try testing.expect(try send(&receiver, 1, &test_dataset) != null);
    }
}

test "a first chunk starts again in the middle of a dataset" {
    var receiver: Receiver = .{};
    const long = padded(max_dataset_len);
    var chunks: Chunks = .init(&long);
    var buffer: [value_len]u8 = undefined;
    for (0..5) |_| try testing.expectEqual(null, try receiver.push(1, chunks.next(&buffer).?));
    try testing.expectEqualSlices(u8, &test_dataset, (try send(&receiver, 1, &test_dataset)).?.slice());
}

test "a dataset cut short by a disconnect does not continue on the next connection" {
    var receiver: Receiver = .{};
    var chunks: Chunks = .init(&test_dataset);
    var buffer: [value_len]u8 = undefined;
    for (0..3) |_| try testing.expectEqual(null, try receiver.push(1, chunks.next(&buffer).?));
    try testing.expectError(error.OutOfSequence, receiver.push(2, chunks.next(&buffer).?));
    try testing.expectEqual(0, std.mem.count(u8, &receiver.partial.bytes, test_dataset[0..10]));
    try testing.expect(try send(&receiver, 2, &test_dataset) != null);
    // It would not have continued after a disconnect in between either.
    try testing.expectError(error.OutOfSequence, receiver.push(3, chunks.next(&buffer).?));
}

test "a reset leaves no key behind" {
    var receiver: Receiver = .{};
    try testing.expect(try send(&receiver, 1, &test_dataset) != null);
    receiver.reset();
    try testing.expect(std.mem.allEqual(u8, &receiver.partial.bytes, 0));
}

test "a malformed dataset is refused once it is complete, and leaves nothing" {
    var receiver: Receiver = .{};
    var broken = test_dataset;
    broken[1] = 9;
    try testing.expectError(error.MalformedDataset, send(&receiver, 1, &broken));
    try testing.expect(std.mem.allEqual(u8, &receiver.partial.bytes, 0));
    try testing.expect(try send(&receiver, 1, &test_dataset) != null);
}

test "a dataset cut anywhere is not an active dataset" {
    try testing.expect(is_active_dataset(&test_dataset));
    for (0..test_dataset.len) |len| try testing.expect(!is_active_dataset(test_dataset[0..len]));
}

test "a dataset without a TLV that a node needs, or with one twice, is refused" {
    var offset: usize = 0;
    while (offset < test_dataset.len) {
        const end = offset + 2 + test_dataset[offset + 1];
        const tlv = test_dataset[offset..end];
        var buffer: [2 * test_dataset.len]u8 = undefined;
        const without = std.fmt.bufPrint(&buffer, "{s}{s}", .{ test_dataset[0..offset], test_dataset[end..] }) catch unreachable;
        try testing.expect(!is_active_dataset(without));
        const twice = std.fmt.bufPrint(&buffer, "{s}{s}", .{ &test_dataset, tlv }) catch unreachable;
        try testing.expect(!is_active_dataset(twice));
        const moved = std.fmt.bufPrint(&buffer, "{s}{s}{s}", .{ test_dataset[0..offset], test_dataset[end..], tlv }) catch unreachable;
        try testing.expect(is_active_dataset(moved));
        offset = end;
    }
}

test "a pending dataset is refused" {
    for ([_][]const u8{
        &(test_dataset ++ .{ 51, 8, 0, 0, 0, 0, 0, 2, 0, 0 }),
        &(test_dataset ++ .{ 52, 4, 0, 0, 0x75, 0x30 }),
        &(test_dataset ++ .{ 52, 1, 0 }),
    }) |dataset| try testing.expect(!is_active_dataset(dataset));
}

test "values that no node can use are refused" {
    const Case = struct { tlv: Tlv, value: []const u8, valid: bool };
    for ([_]Case{
        .{ .tlv = .channel, .value = &.{ 0, 0, 11 }, .valid = true },
        .{ .tlv = .channel, .value = &.{ 0, 0, 26 }, .valid = true },
        .{ .tlv = .channel, .value = &.{ 0, 0, 10 }, .valid = false },
        .{ .tlv = .channel, .value = &.{ 0, 0, 27 }, .valid = false },
        .{ .tlv = .channel, .value = &.{ 1, 0, 11 }, .valid = false },
        .{ .tlv = .channel, .value = &.{ 0, 11 }, .valid = false },
        .{ .tlv = .pan_id, .value = &.{ 0xff, 0xff }, .valid = false },
        .{ .tlv = .network_name, .value = "", .valid = false },
        .{ .tlv = .network_name, .value = "sixteen bytes ok", .valid = true },
        .{ .tlv = .network_name, .value = "seventeen bytes..", .valid = false },
        .{ .tlv = .network_name, .value = &.{0xff}, .valid = false },
        .{ .tlv = .extended_pan_id, .value = &@as([8]u8, @splat(0)), .valid = false },
        .{ .tlv = .extended_pan_id, .value = &@as([8]u8, @splat(0xff)), .valid = false },
        .{ .tlv = .extended_pan_id, .value = &.{ 0, 0, 0, 0, 0, 0, 0, 1 }, .valid = true },
        .{ .tlv = .mesh_local_prefix, .value = &.{ 0x20, 1, 0, 0, 0, 0, 0, 0 }, .valid = false },
        .{ .tlv = .network_key, .value = &@as([15]u8, @splat(1)), .valid = false },
        .{ .tlv = .network_name, .value = "tab\t", .valid = false },
        .{ .tlv = .channel_mask, .value = &.{ 0, 4, 0 }, .valid = false },
        .{ .tlv = .channel_mask, .value = &.{ 0, 4, 0, 0, 0, 0x20 }, .valid = true },
        .{ .tlv = .channel_mask, .value = &.{ 0, 4, 0, 0x20, 0, 0 }, .valid = false },
        .{ .tlv = .channel_mask, .value = &.{ 0, 3, 0, 0x1f, 0xff }, .valid = false },
        .{ .tlv = .channel_mask, .value = &.{ 2, 1, 0xff, 0, 4, 0, 0x10, 0, 0 }, .valid = true },
        .{ .tlv = .channel_mask, .value = &.{ 2, 1, 0xff }, .valid = false },
    }) |case| try testing.expectEqual(case.valid, case.tlv.is_valid(case.value));
}

test "random bytes never leave the receiver unless they are a dataset" {
    var prng: std.Random.DefaultPrng = .init(0x7ead);
    const random = prng.random();
    var receiver: Receiver = .{};
    for (0..200_000) |_| {
        var chunk: [value_len + 1]u8 = undefined;
        random.bytes(&chunk);
        // Mostly plausible headers, so that sequences grow.
        if (random.uintLessThan(u8, 8) != 0) chunk[0] = receiver.next;
        const link: u32 = @intFromBool(random.uintLessThan(u8, 64) == 0);
        const complete = receiver.push(link, chunk[0..random.uintAtMost(usize, chunk.len)]) catch continue;
        if (complete) |dataset| try testing.expect(is_active_dataset(dataset.slice()));
    }
}

test "a status survives the trip, and a value that is not one is refused" {
    const status: Status = .{ .state = .router, .failure = .start_failed, .rloc16 = 0x5c00, .datasets = 7 };
    const value = status.encode();
    try testing.expectEqualSlices(u8, &.{ 3, 2, 0x00, 0x5c, 7 }, &value);
    try testing.expectEqual(status, try Status.decode(&value));
    try testing.expectError(error.InvalidStatus, Status.decode(value[0..4]));
    try testing.expectError(error.InvalidStatus, Status.decode(&.{ 5, 0, 0, 0, 0 }));
    try testing.expectError(error.InvalidStatus, Status.decode(&.{ 0, 3, 0, 0, 0 }));
}

test "losing the network counts, and turning Thread off does not" {
    var attachment: Attachment = .{};
    for ([_]State{ .waiting, .joining, .child, .router, .leader }) |state| attachment.update(state);
    try testing.expectEqual(0, attachment.losses);
    for ([_]State{ .joining, .joining, .child }) |state| attachment.update(state);
    try testing.expectEqual(1, attachment.losses);
    for ([_]State{ .waiting, .joining, .child, .joining }) |state| attachment.update(state);
    try testing.expectEqual(2, attachment.losses);
}
