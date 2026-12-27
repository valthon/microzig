//! The controller can interrupt the driver on return from a masked section,
//! or call it back before or after taking a packet.
const std = @import("std");
const api = @import("ble_calls.zig");
pub const Driver = @import("ble_state.zig").Controller(@import("radio_drivers"), calls);
pub var driver: Driver = .{};
pub var radio: Fake = .{};

pub const Fake = struct {
    masked: bool = false,
    sw0_enabled: bool = false,
    radio_enabled: bool = false,
    pending: bool = false,
    now: u64 = 12345,
    waits: usize = 0,
    calls_started: usize = 0,
    calls_finished: usize = 0,
    accepted: usize = 0,
    completed: usize = 0,
    processed: [4]u32 = @splat(0),
    runs: usize = 0,
    answer: i16 = 0,
    start_status: u32 = 0,
    sent: [261]u8 = undefined,
    len: usize = 0,
    at: ?enum { unmask, middle, end, wake } = null,
    skip: usize = 0,
    action: enum { fail, raise, deliver } = .fail,
    packet: ?[]const u8 = null,

    fn step(self: *Fake, point: @TypeOf(self.at)) void {
        if (self.at != point) return;
        if (self.skip != 0) {
            self.skip -= 1;
            return;
        }
        self.at = null;
        switch (self.action) {
            .fail => driver.fail(.{ .rail = 42 }),
            .raise => driver.raise_events(5),
            .deliver => driver.transmit(self.packet.?),
        }
    }

    fn begin(self: *Fake) void {
        std.debug.assert(!self.masked);
        self.calls_started += 1;
        self.step(.middle);
    }

    fn end(self: *Fake) void {
        self.step(.end);
        self.calls_finished += 1;
    }
};

pub fn reset() void {
    driver = .{};
    radio = .{};
}

fn enter() bool {
    const old = radio.masked;
    radio.masked = true;
    return old;
}

fn leave(old: bool) void {
    std.debug.assert(radio.masked);
    radio.masked = old;
    if (!old) radio.step(.unmask);
}

fn start() u32 {
    radio.begin();
    radio.radio_enabled = true;
    radio.end();
    return radio.start_status;
}

fn process(bits: u32) void {
    radio.begin();
    radio.processed[radio.runs] = bits;
    radio.runs += 1;
    radio.end();
}

fn send(bytes: []u8) i16 {
    radio.begin();
    if (radio.answer == 0) {
        radio.accepted += 1;
        @memcpy(radio.sent[0..bytes.len], bytes);
        radio.len = bytes.len;
    }
    radio.end();
    return radio.answer;
}

fn complete() void {
    radio.begin();
    radio.completed += 1;
    radio.end();
}

pub fn interrupt() void {
    radio.begin();
    radio.end();
}

fn enable_sw0() void {
    radio.sw0_enabled = true;
}

fn disable() void {
    radio.sw0_enabled = false;
    radio.radio_enabled = false;
}

fn pend() void {
    radio.pending = true;
}

pub fn sw0() void {
    radio.pending = false;
    driver.sw0();
}

fn now_us() u64 {
    return radio.now;
}

fn wait(remaining_us: u64) void {
    std.debug.assert(radio.masked);
    radio.waits += 1;
    radio.now += @min(remaining_us, 1000);
    if (radio.at == .wake) radio.at = .unmask;
}

pub const calls: api.Calls = .{
    .mask = .{ .enter = enter, .leave = leave },
    .start = start,
    .process_events = process,
    .hci_receive = send,
    .transmit_complete = complete,
    .enable_sw0 = enable_sw0,
    .disable_lines = disable,
    .pend_sw0 = pend,
    .now_us = now_us,
    .wait = wait,
};
