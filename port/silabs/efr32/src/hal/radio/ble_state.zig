//! One controller per boot. The library holds each packet until completion.
//! See docs/design/efr32-ble.md for the phases and admission rule.
const std = @import("std");
const api = @import("ble_calls.zig");

pub const Fault = union(enum) {
    rail: u32,
    start: u32,
    hci: i16,
    slot_full,
    unexpected_start,
    unknown_clock: u32,
};

const Phase = enum { off, starting, enabled, failed };
const Kind = enum(u8) { command = 1, acl = 2, event = 4 };

// Core Vol 4 Part E §5.4.1, §5.4.2 and §5.4.4. Without the H4 type octet.
fn valid(kind: Kind, bytes: []const u8) bool {
    if (bytes.len > 260) return false;
    return switch (kind) {
        .command => bytes.len >= 3 and bytes.len - 3 == bytes[2],
        .event => bytes.len >= 2 and bytes.len - 2 == bytes[1],
        .acl => bytes.len >= 4 and bytes.len - 4 == (@as(u16, bytes[2]) | (@as(u16, bytes[3]) << 8)),
    };
}

pub fn Controller(comptime drivers: type, comptime raw: api.Calls) type {
    return struct {
        const Self = @This();
        const Interface = drivers.base.HCI_Transport;
        const Error = Interface.Error;
        const Packet = Interface.Packet;
        const EnableError = error{ AlreadyEnabled, ControllerFailed };

        phase: Phase = .off,
        first_fault: ?Fault = null,
        events: u32 = 0,
        full: bool = false,
        bytes: []const u8 = undefined,
        received_us: Interface.ReceiptTime = undefined,

        pub fn enable(self: *Self) EnableError!void {
            try self.begin_enable();
            try self.start();
        }

        /// The binding prepares the engines and antenna between begin_enable
        /// and start. Only a failure before the library starts is retryable.
        pub fn begin_enable(self: *Self) EnableError!void {
            const old = raw.mask.enter();
            defer raw.mask.leave(old);
            switch (self.phase) {
                .off => self.phase = .starting,
                .starting, .enabled => return error.AlreadyEnabled,
                .failed => return error.ControllerFailed,
            }
        }

        pub fn cancel_enable(self: *Self) void {
            const old = raw.mask.enter();
            defer raw.mask.leave(old);
            if (self.phase == .starting) self.phase = .off;
        }

        pub fn start(self: *Self) EnableError!void {
            {
                const old = raw.mask.enter();
                defer raw.mask.leave(old);
                if (self.phase != .starting) {
                    self.fail_locked(.unexpected_start);
                    return error.ControllerFailed;
                }
                raw.enable_sw0();
            }
            const status = raw.start();
            const old = raw.mask.enter();
            defer raw.mask.leave(old);
            if (status != 0) self.fail_locked(.{ .start = status });
            if (self.phase == .failed) return error.ControllerFailed;
            self.phase = .enabled;
        }

        pub fn fail(self: *Self, reason: Fault) void {
            const old = raw.mask.enter();
            defer raw.mask.leave(old);
            self.fail_locked(reason);
        }

        fn fail_locked(self: *Self, reason: Fault) void {
            if (self.phase == .failed) return;
            self.first_fault = reason;
            self.phase = .failed;
            raw.disable_lines();
        }

        pub fn fault(self: *const Self) ?Fault {
            const old = raw.mask.enter();
            defer raw.mask.leave(old);
            return self.first_fault;
        }

        pub fn starting(self: *const Self) bool {
            const old = raw.mask.enter();
            defer raw.mask.leave(old);
            return self.phase == .starting;
        }

        fn running(self: *const Self) bool {
            return self.phase == .starting or self.phase == .enabled;
        }

        pub fn raise_events(self: *Self, bits: u32) void {
            const old = raw.mask.enter();
            defer raw.mask.leave(old);
            if (!self.running()) return;
            self.events |= bits;
            raw.pend_sw0();
        }

        // A call admitted before a fault can enable a line after it.
        fn admit_interrupt(self: *const Self) bool {
            if (self.running()) return true;
            raw.disable_lines();
            return false;
        }

        pub fn radio_interrupt(self: *Self, handler: *const fn () void) void {
            {
                const old = raw.mask.enter();
                defer raw.mask.leave(old);
                if (!self.admit_interrupt()) return;
            }
            handler();
        }

        pub fn sw0(self: *Self) void {
            const bits = take: {
                const old = raw.mask.enter();
                defer raw.mask.leave(old);
                if (!self.admit_interrupt()) return;
                const bits = self.events;
                self.events = 0;
                break :take bits;
            };
            // An event between exception entry and the take can leave a
            // second SW0 pending with nothing left to process.
            if (bits != 0) raw.process_events(bits);
        }

        /// The library calls this with the H4 type still on the packet.
        pub fn transmit(self: *Self, bytes: []const u8) void {
            const old = raw.mask.enter();
            defer raw.mask.leave(old);
            if (!self.running()) return;
            if (@atomicLoad(bool, &self.full, .acquire)) {
                self.fail_locked(.slot_full);
                return;
            }
            self.bytes = bytes;
            if (Interface.observe_receipt_time) self.received_us = raw.now_us();
            @atomicStore(bool, &self.full, true, .release);
        }

        pub fn packet_ready(self: *const Self) bool {
            const old = raw.mask.enter();
            defer raw.mask.leave(old);
            return self.phase == .failed or @atomicLoad(bool, &self.full, .acquire);
        }

        fn check_enabled(self: *const Self) Error!void {
            switch (self.phase) {
                .enabled => {},
                .failed => return error.TransportFailed,
                .off, .starting => return error.NotEnabled,
            }
        }

        fn send(self: *Self, kind: Kind, bytes: []const u8) Error!void {
            var h4: [261]u8 = undefined;
            // Encryption commands stage the long-term key here.
            defer std.crypto.secureZero(u8, &h4);
            const ok = valid(kind, bytes);
            if (ok) {
                h4[0] = @backingInt(kind);
                @memcpy(h4[1..][0..bytes.len], bytes);
            }
            {
                const old = raw.mask.enter();
                defer raw.mask.leave(old);
                try self.check_enabled();
                if (!ok) return error.InvalidPacket;
            }
            // Only the library knows whether it took the packet.
            switch (raw.hci_receive(h4[0 .. bytes.len + 1])) {
                0 => {},
                -1 => return error.NoBuffer,
                -2 => return error.InvalidPacket,
                else => |code| {
                    self.fail(.{ .hci = code });
                    return error.TransportFailed;
                },
            }
        }

        pub fn send_command(self: *Self, bytes: []const u8) Error!void {
            return self.send(.command, bytes);
        }

        pub fn send_acl(self: *Self, bytes: []const u8) Error!void {
            return self.send(.acl, bytes);
        }

        fn copy(self: *const Self) Error!Packet {
            if (self.bytes.len == 0) return error.InvalidPacket;
            const kind: Kind = switch (self.bytes[0]) {
                2 => .acl,
                4 => .event,
                else => return error.InvalidPacket,
            };
            const bytes = self.bytes[1..];
            if (!valid(kind, bytes)) return error.InvalidPacket;
            var packet: Packet = undefined;
            packet.kind = if (kind == .acl) .acl else .event;
            packet.len = @intCast(bytes.len);
            if (Interface.observe_receipt_time) packet.received_us = self.received_us;
            @memcpy(packet.bytes[0..bytes.len], bytes);
            return packet;
        }

        pub fn receive(self: *Self, timeout_ms: u32) Error!Packet {
            const since = raw.now_us();
            const limit = @as(u64, timeout_ms) * 1000;
            while (true) {
                const old = raw.mask.enter();
                defer raw.mask.leave(old);
                if (@atomicLoad(bool, &self.full, .acquire)) break;
                try self.check_enabled();
                const elapsed = raw.now_us() - since;
                if (elapsed >= limit) return error.Timeout;
                raw.wait(limit - elapsed);
            }
            // Keep the slot full through the copy, even on malformed input.
            // Completion can hand over the next packet before returning.
            const result = self.copy();
            {
                const old = raw.mask.enter();
                defer raw.mask.leave(old);
                @atomicStore(bool, &self.full, false, .release);
                if (self.phase == .failed) return result;
            }
            raw.transmit_complete();
            return result;
        }

        pub fn transport(self: *Self) Interface {
            return .{ .ptr = self, .vtable = &.{
                .send_command_fn = Adapter.send_command,
                .send_acl_fn = Adapter.send_acl,
                .receive_fn = Adapter.receive,
                .now_ms_fn = Adapter.now_ms,
            } };
        }

        const Adapter = struct {
            fn from(ptr: *anyopaque) *Self {
                return @ptrCast(@alignCast(ptr));
            }

            fn send_command(ptr: *anyopaque, bytes: []const u8) Error!void {
                return from(ptr).send_command(bytes);
            }

            fn send_acl(ptr: *anyopaque, bytes: []const u8) Error!void {
                return from(ptr).send_acl(bytes);
            }

            fn receive(ptr: *anyopaque, timeout_ms: u32) Error!Packet {
                return from(ptr).receive(timeout_ms);
            }

            fn now_ms(_: *anyopaque) u64 {
                return raw.now_us() / 1000;
            }
        };
    };
}
