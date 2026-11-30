//! Bluetooth HCI packet transport between a single host and a controller.
//! Packets omit the H4 type byte. The host serializes commands and tracks credits.

const HCI_Transport = @This();

ptr: *anyopaque,
vtable: *const VTable,

pub const Error = error{ Busy, Timeout, TransportFailed, ReceiveOverflow, InvalidPacket, NoBuffer, NotEnabled };

pub const PacketKind = enum { event, acl };
pub const Packet = struct {
    kind: PacketKind,
    len: u16,
    bytes: [260]u8,

    pub fn data(self: *const Packet) []const u8 {
        return self.bytes[0..self.len];
    }
};

pub const VTable = struct {
    send_command_fn: *const fn (*anyopaque, []const u8) Error!void,
    send_acl_fn: *const fn (*anyopaque, []const u8) Error!void,
    receive_fn: *const fn (*anyopaque, u32) Error!Packet,
    now_ms_fn: *const fn (*anyopaque) u64,
};

/// Send a command. Success copies the data before returning. An error accepts no packet.
pub fn send_command(self: HCI_Transport, data: []const u8) Error!void {
    return self.vtable.send_command_fn(self.ptr, data);
}

/// Send an ACL packet. Success copies the data before returning. An error accepts no packet.
pub fn send_acl(self: HCI_Transport, data: []const u8) Error!void {
    return self.vtable.send_acl_fn(self.ptr, data);
}

/// Receive one packet by value. A zero timeout checks for a ready packet without waiting.
pub fn receive(self: HCI_Transport, timeout_ms: u32) Error!Packet {
    return self.vtable.receive_fn(self.ptr, timeout_ms);
}

/// Monotonic clock in milliseconds for host deadlines.
pub fn now_ms(self: HCI_Transport) u64 {
    return self.vtable.now_ms_fn(self.ptr);
}
