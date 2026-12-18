//! Shared MAC security register programming and readback for TX and enhanced ACK.
const std = @import("std");

pub const Word = enum {
    SEC_KEY0,
    SEC_KEY1,
    SEC_KEY2,
    SEC_KEY3,
    SEC_EXTEND_ADDRESS0,
    SEC_EXTEND_ADDRESS1,
};
const key_words = [_]Word{ .SEC_KEY0, .SEC_KEY1, .SEC_KEY2, .SEC_KEY3 };
const address_words = [_]Word{ .SEC_EXTEND_ADDRESS0, .SEC_EXTEND_ADDRESS1 };

pub const Control = struct { enabled: bool, payload: u7 };

pub fn program(bus: anytype, key: *const [16]u8, extended: [8]u8, payload: u7) bool {
    inline for (key_words, 0..) |reg, i|
        bus.write_security_word(reg, std.mem.readInt(u32, key[i * 4 ..][0..4], .little));
    inline for (address_words, 0..) |reg, i|
        bus.write_security_word(reg, std.mem.readInt(u32, extended[i * 4 ..][0..4], .little));
    bus.write_security_control(.{ .enabled = true, .payload = payload });
    bus.security_fence();
    var verified = true;
    inline for (key_words, 0..) |reg, i|
        verified = (bus.read_security_word(reg) == std.mem.readInt(u32, key[i * 4 ..][0..4], .little)) and verified;
    inline for (address_words, 0..) |reg, i|
        verified = (bus.read_security_word(reg) == std.mem.readInt(u32, extended[i * 4 ..][0..4], .little)) and verified;
    const control = bus.read_security_control();
    return verified and control.enabled and control.payload == payload;
}

/// Zeroes the key registers even when the engine reads back enabled.
pub fn wipe(bus: anytype) bool {
    bus.write_security_control(.{ .enabled = false, .payload = 0 });
    bus.security_fence();
    var verified = !bus.read_security_control().enabled;
    inline for (key_words) |reg| bus.write_security_word(reg, 0);
    bus.security_fence();
    inline for (key_words) |reg| verified = (bus.read_security_word(reg) == 0) and verified;
    return verified;
}

/// Host register bank. Fault injection changes readback after the write.
pub const Fixture = struct {
    words: [key_words.len + address_words.len]u32 = @splat(0),
    control: Control = .{ .enabled = false, .payload = 0 },
    mismatch: ?Word = null,
    enable_stuck: bool = false,
    key_reads: usize = 0,

    pub fn write_security_word(self: *Fixture, comptime word: Word, value: u32) void {
        self.words[@backingInt(word)] = value;
    }

    pub fn read_security_word(self: *Fixture, comptime word: Word) u32 {
        if (@backingInt(word) < key_words.len) self.key_reads += 1;
        const value = self.words[@backingInt(word)];
        return if (self.mismatch == word) value ^ 1 else value;
    }

    pub fn write_security_control(self: *Fixture, control: Control) void {
        self.control = control;
    }

    pub fn read_security_control(self: *const Fixture) Control {
        return .{ .enabled = self.control.enabled or self.enable_stuck, .payload = self.control.payload };
    }

    pub fn security_fence(_: *Fixture) void {}
};
