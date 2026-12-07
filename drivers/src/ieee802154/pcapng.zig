//! Little-endian pcapng blocks and IEEE 802.15.4 TAP (§2–3).
const std = @import("std");
const Radio = @import("../base/IEEE802154_Radio.zig");

pub const max_comment_len = 192;
const timed_tap_len = 60;
const untimed_tap_len = 36;
const max_packet_len = timed_tap_len + Radio.max_psdu_len;

pub const Block = struct {
    // EPB prefix, padded packet, flags, drop count, comment, end option, trailer.
    buf: [28 + padded(max_packet_len) + 8 + 12 + 4 + max_comment_len + 4 + 4]u8 = undefined,
    len: usize = 0,

    pub fn bytes(self: *const Block) []const u8 {
        return self.buf[0..self.len];
    }

    fn put(self: *Block, comptime T: type, value: T) void {
        const size = @sizeOf(T);
        std.mem.writeInt(T, self.buf[self.len..][0..size], value, .little);
        self.len += size;
    }

    fn append(self: *Block, data: []const u8) void {
        @memcpy(self.buf[self.len..][0..data.len], data);
        self.len += data.len;
    }

    fn pad(self: *Block) void {
        const end = padded(self.len);
        @memset(self.buf[self.len..end], 0);
        self.len = end;
    }

    fn field(self: *Block, kind: u16, value: []const u8) void {
        self.put(u16, kind);
        self.put(u16, @intCast(value.len));
        self.append(value);
        self.pad();
    }

    fn int_field(self: *Block, kind: u16, comptime T: type, value: T) void {
        var buf: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &buf, value, .little);
        self.field(kind, &buf);
    }

    fn timestamp(self: *Block, us: u64) void {
        self.put(u32, @intCast(us >> 32));
        self.put(u32, @truncate(us));
    }

    fn begin(kind: u32) Block {
        var block: Block = .{};
        block.put(u32, kind);
        block.put(u32, 0);
        return block;
    }

    fn finish(self: *Block) void {
        self.put(u32, 0); // opt_endofopt
        const size: u32 = @intCast(self.len + 4);
        self.put(u32, size);
        std.mem.writeInt(u32, self.buf[4..8], size, .little);
    }
};

fn padded(len: usize) usize {
    return std.mem.alignForward(usize, len, 4);
}

pub fn section(comment: []const u8) Block {
    var block = Block.begin(0x0a0d0d0a);
    block.put(u32, 0x1a2b3c4d);
    block.put(u16, 1);
    block.put(u16, 0);
    block.put(u64, std.math.maxInt(u64)); // Section length unspecified.
    block.field(1, comment);
    block.finish();
    return block;
}

pub fn interface() Block {
    var block = Block.begin(1);
    block.put(u16, 283); // LINKTYPE_IEEE802_15_4_TAP
    block.put(u16, 0);
    block.put(u32, max_packet_len);
    block.int_field(9, u8, 6); // if_tsresol, decimal microseconds
    block.finish();
    return block;
}

pub fn packet(frame: Radio.RxFrame, timestamp_us: u64, drops: u64, comment: []const u8) Block {
    const psdu_len = frame.bytes.len + frame.fcs.len;
    const tap_len: u16 = if (frame.timestamp_us != null) timed_tap_len else untimed_tap_len;
    const captured_len: u32 = tap_len + @as(u32, @intCast(psdu_len));
    var block = Block.begin(6);
    block.put(u32, 0); // Interface ID
    block.timestamp(timestamp_us);
    block.put(u32, captured_len);
    block.put(u32, captured_len);

    block.put(u16, 0); // TAP version and reserved byte
    block.put(u16, tap_len);
    block.int_field(0, u8, 1); // 16-bit CRC
    block.int_field(1, u32, @bitCast(@as(f32, @floatFromInt(frame.rssi))));
    block.field(3, &.{ frame.channel, 0, 0 }); // LE channel number, page zero
    if (frame.timestamp_us) |sfd_us| {
        // IEEE 802.15.4-2006 §6.5. The PHR octet and PSDU follow the SFD.
        const duration_us = 32 * (1 + @as(u64, psdu_len));
        block.int_field(5, u64, sfd_us *| 1000);
        block.int_field(6, u64, (sfd_us +| duration_us) *| 1000);
    }
    block.int_field(10, u8, frame.lqi);
    block.append(frame.bytes);
    block.append(&frame.fcs);
    block.pad();

    const inbound: u32 = 1;
    const crc_error: u32 = 1 << 24;
    block.int_field(2, u32, inbound | if (frame.fcs_ok) @as(u32, 0) else crc_error);
    if (drops != 0) block.int_field(4, u64, drops);
    if (comment.len != 0) block.field(1, comment);
    block.finish();
    return block;
}

pub fn statistics(timestamp_us: u64, received: u64, dropped: u64, report: []const u8) Block {
    var block = Block.begin(5);
    block.put(u32, 0); // Interface ID
    block.timestamp(timestamp_us);
    block.field(1, report);
    block.int_field(4, u64, received); // isb_ifrecv
    block.int_field(5, u64, dropped); // isb_ifdrop
    block.finish();
    return block;
}
