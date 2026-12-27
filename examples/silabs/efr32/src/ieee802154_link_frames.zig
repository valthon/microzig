//! The frames of `ieee802154_link`, and what it does with a received one. It is
//! apart from the image so that a test on the host can run it.
const std = @import("std");

/// `drivers` is MicroZig's.
pub fn Link(comptime drivers: type) type {
    return struct {
        const mac = drivers.ieee802154;
        const RxFrame = drivers.base.IEEE802154_Radio.RxFrame;

        pub const pan = 0x4d47;
        pub const broadcast = 0xffff;
        pub const payload = "ieee802154_link";
        const header_len = 9;
        pub const plain_len = header_len + payload.len;

        // A version-2 frame from an extended address, encrypted, with a MIC of 4 octets.
        pub const security_level = 5;
        pub const secured_header_len = 21;
        const mic_len = mac.ccm.mic_len(security_level);
        pub const secured_len = secured_header_len + payload.len + mic_len;
        pub const key_index = 1;
        /// Everybody can read this key, and a reset starts its frame counter again. So
        /// the secured frames only show that both boards agree. They hide nothing.
        pub const key = "802.15.4 example".*;

        pub const Counters = struct {
            received: u32 = 0,
            secured: u32 = 0,
            refused: u32 = 0,
            receive_errors: u32 = 0,
            sent: u32 = 0,
            acked: u32 = 0,
            not_acked: u32 = 0,
            channel_busy: u32 = 0,
            not_sent: u32 = 0,
            faults: u32 = 0,
            last_rssi: i8 = 0,
        };

        /// A data frame of version 0 with short addresses in one PAN. It asks for an
        /// ACK unless it is a broadcast.
        pub fn data_frame(sequence: u8, to: u16, from: u16) [plain_len]u8 {
            var frame: [plain_len]u8 = undefined;
            frame[0] = if (to == broadcast) 0x41 else 0x61;
            frame[1] = 0x88;
            frame[2] = sequence;
            std.mem.writeInt(u16, frame[3..5], pan, .little);
            std.mem.writeInt(u16, frame[5..7], to, .little);
            std.mem.writeInt(u16, frame[7..9], from, .little);
            frame[header_len..].* = payload.*;
            return frame;
        }

        /// The radio's driver writes the counter, encrypts the payload and adds the MIC.
        pub fn secured_frame(sequence: u8, to: u16, from: [8]u8) [secured_len]u8 {
            var frame: [secured_len]u8 = @splat(0);
            // Data, secured, ACK requested, one PAN ID, version 2, to a short address from an extended one.
            std.mem.writeInt(u16, frame[0..2], 0xe869, .little);
            frame[2] = sequence;
            std.mem.writeInt(u16, frame[3..5], pan, .little);
            std.mem.writeInt(u16, frame[5..7], to, .little);
            frame[7..15].* = from;
            // Key ID mode 1.
            frame[15] = security_level | 1 << 3;
            frame[20] = key_index;
            frame[secured_header_len..][0..payload.len].* = payload.*;
            return frame;
        }

        /// The secured frame carries our payload and its MIC is right.
        fn is_genuine(cipher: anytype, bytes: *const [secured_len]u8) bool {
            const header = mac.frame.parse(bytes) catch return false;
            const security = header.security orelse return false;
            const source = header.source orelse return false;
            // Version 2 can leave it out.
            const counter = security.counter orelse return false;
            if (header.payload_offset != secured_header_len or security.level != security_level or
                security.key_index != key_index or source != .extended) return false;
            const nonce: mac.ccm.Nonce = .{ .extended = source.extended, .counter = counter, .level = security_level };
            // CCM* encrypts and decrypts with the same key stream. The MIC is over the
            // plaintext, so sealing it again gives the frame that the sender made.
            const encrypted = bytes[secured_header_len..][0..payload.len];
            var plaintext: [payload.len]u8 = undefined;
            var mic: [mic_len]u8 = undefined;
            mac.ccm.seal(cipher, nonce, bytes[0..secured_header_len], encrypted, &plaintext, &mic) catch return false;
            if (!std.mem.eql(u8, &plaintext, payload)) return false;
            var again: [payload.len]u8 = undefined;
            mac.ccm.seal(cipher, nonce, bytes[0..secured_header_len], &plaintext, &again, &mic) catch return false;
            return std.mem.eql(u8, &mic, bytes[secured_len - mic_len ..]);
        }

        /// The board that sent one of our frames.
        fn sender(bytes: []const u8) ?u16 {
            if (bytes.len != plain_len or !std.mem.eql(u8, bytes[header_len..], payload)) return null;
            return std.mem.readInt(u16, bytes[7..9], .little);
        }

        /// Counts a received frame, and returns the board that sent it if it is a plain
        /// one of ours.
        pub fn receive(counters: *Counters, cipher: anytype, frame: *const RxFrame) ?u16 {
            counters.received += 1;
            counters.last_rssi = frame.rssi;
            if (frame.bytes.len == secured_len) {
                if (is_genuine(cipher, frame.bytes[0..secured_len])) counters.secured += 1 else counters.refused += 1;
            }
            return sender(frame.bytes);
        }
    };
}
