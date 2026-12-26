//! Which generic clock channels are in use, and how to turn them on and off.
//!
//! The hardware does not tell. A write to CLKEN reads back only once it has crossed into the channel's
//! clock domain (DS 15.6.3.1). A generator that nothing uses may stand still until a peripheral asks
//! for its clock, so CLKEN can read 0 on a channel that is on.
const std = @import("std");

pub const Error = error{ Timeout, ChannelInUse, ChannelLocked };

/// A channel's CLKCTRL register. `enabled` is CLKEN as it reads.
pub const State = struct { generator: u4, enabled: bool, locked: bool };

pub const Channels = struct {
    /// The channels that `connect` turned on, by ID.
    connected: std.StaticBitSet(64) = .empty,

    pub fn connect(channels: *Channels, io: anytype, id: u6, generator: u4) Error!void {
        if (!io.idle()) return error.Timeout;
        const state = io.read(id);
        // DS 15.6.3.4. Nothing changes a locked channel before the next power-up.
        if (state.locked) return if (state.generator == generator) {} else error.ChannelLocked;
        if (state.enabled or channels.connected.isSet(id))
            return if (state.generator == generator) channels.connected.set(id) else error.ChannelInUse;
        // DS 15.6.3.3. Select the generator while the channel is off.
        io.write(id, generator, false);
        if (!io.idle()) return error.Timeout;
        // Before the wait, so that `disconnect` works after a time-out.
        channels.connected.set(id);
        io.write(id, generator, true);
        if (!io.idle()) return error.Timeout;
    }

    pub fn disconnect(channels: *Channels, io: anytype, id: u6) Error!void {
        if (!io.idle()) return error.Timeout;
        const state = io.read(id);
        if (state.locked) return error.ChannelLocked;
        if (!state.enabled and !channels.connected.isSet(id)) return;
        // CLKEN clears on the channel's own clock, which may stand still. Generator 0 always runs. The
        // glitch that DS 15.6.3.3 warns of reaches no user, since they have stopped.
        io.write(id, 0, true);
        if (!io.idle()) return error.Timeout;
        io.write(id, 0, false);
        if (!io.idle() or !io.wait_off(id)) return error.Timeout;
        channels.connected.unset(id);
    }

    /// After a reset of GCLK, which turns every channel off that is not locked (DS 15.6.2.2).
    pub fn forget(channels: *Channels) void {
        channels.connected = .empty;
    }
};

/// GCLK with the peripherals that use its clocks. CLKEN crosses into the channel's clock domain, and a
/// generator other than 0 runs only while a peripheral uses it.
const Fake = struct {
    const Channel = struct {
        generator: u4 = 0,
        written: bool = false,
        reads: bool = false,
        locked: bool = false,
        used: bool = false,
    };

    channels: [64]Channel = @splat(.{}),
    writes: usize = 0,
    /// The wait for an idle GCLK that expires, counted from the next one.
    busy_at: ?usize = null,

    fn synchronize(channel: *Channel) void {
        if (channel.generator == 0 or channel.used) channel.reads = channel.written;
    }

    fn use(fake: *Fake, id: u6, used: bool) void {
        fake.channels[id].used = true;
        synchronize(&fake.channels[id]);
        fake.channels[id].used = used;
    }

    fn lock(fake: *Fake, id: u6) void {
        fake.channels[id].locked = true;
    }

    /// DS 15.6.2.2 and 15.6.3.4.
    fn reset(fake: *Fake) void {
        for (&fake.channels) |*channel| {
            if (!channel.locked) channel.* = .{};
        }
    }

    fn expect_running(fake: *Fake, id: u6, generator: u4) !void {
        try std.testing.expect(fake.channels[id].written);
        try std.testing.expectEqual(generator, fake.channels[id].generator);
    }

    pub fn idle(fake: *Fake) bool {
        const left = fake.busy_at orelse return true;
        fake.busy_at = if (left == 0) null else left - 1;
        return left != 0;
    }
    pub fn read(fake: *Fake, id: u6) State {
        const channel = fake.channels[id];
        return .{ .generator = channel.generator, .enabled = channel.reads, .locked = channel.locked };
    }
    pub fn write(fake: *Fake, id: u6, generator: u4, enabled: bool) void {
        fake.writes += 1;
        const channel = &fake.channels[id];
        if (channel.locked) return;
        // DS 15.6.3.3. Only the way to generator 0 changes the generator of an enabled channel.
        if (channel.written and generator != 0) std.debug.assert(generator == channel.generator);
        channel.generator = generator;
        channel.written = enabled;
        synchronize(channel);
    }
    pub fn wait_off(fake: *Fake, id: u6) bool {
        return !fake.read(id).enabled;
    }
};

const channel_id = 27;

test "a channel on a generator that nothing uses connects although CLKEN reads 0" {
    var fake: Fake = .{};
    var channels: Channels = .{};
    try channels.connect(&fake, channel_id, 6);
    try fake.expect_running(channel_id, 6);
    try std.testing.expect(!fake.read(channel_id).enabled);

    const writes = fake.writes;
    try channels.connect(&fake, channel_id, 6);
    try std.testing.expectEqual(writes, fake.writes);
}

test "a connected channel refuses another generator whether or not CLKEN reads 1" {
    for ([_]bool{ false, true }) |used| {
        var fake: Fake = .{};
        var channels: Channels = .{};
        try channels.connect(&fake, channel_id, 6);
        if (used) fake.use(channel_id, true);
        try std.testing.expectError(error.ChannelInUse, channels.connect(&fake, channel_id, 7));
        try fake.expect_running(channel_id, 6);
        // Another channel is free.
        try channels.connect(&fake, channel_id + 1, 0);
    }
}

test "a channel that an earlier image left on is in use" {
    var fake: Fake = .{};
    fake.channels[channel_id] = .{ .generator = 6, .written = true, .reads = true, .used = true };
    var channels: Channels = .{};
    try std.testing.expectError(error.ChannelInUse, channels.connect(&fake, channel_id, 7));
    try channels.connect(&fake, channel_id, 6);
    try channels.disconnect(&fake, channel_id);
    try std.testing.expect(!fake.channels[channel_id].written);
}

test "disconnect turns a channel off before, during and after its use" {
    for (0..3) |phase| {
        var fake: Fake = .{};
        var channels: Channels = .{};
        try channels.connect(&fake, channel_id, 6);
        if (phase > 0) fake.use(channel_id, phase == 1);
        try channels.disconnect(&fake, channel_id);
        try std.testing.expect(!fake.channels[channel_id].written and !fake.read(channel_id).enabled);
        fake.channels[channel_id].used = false;
        try channels.connect(&fake, channel_id, 7);
        try fake.expect_running(channel_id, 7);
    }
}

test "disconnect leaves a channel alone that is off" {
    var fake: Fake = .{};
    fake.channels[channel_id].generator = 2;
    var channels: Channels = .{};
    try channels.disconnect(&fake, channel_id);
    try std.testing.expectEqual(0, fake.writes);
}

test "a locked channel is connected to its generator and to no other" {
    var fake: Fake = .{};
    var before: Channels = .{};
    try before.connect(&fake, channel_id, 0);
    fake.channels[channel_id].generator = 5;
    fake.lock(channel_id);
    // A reset clears RAM and keeps the lock.
    for ([_]bool{ true, false }) |enabled| {
        fake.reset();
        fake.channels[channel_id].reads = enabled;
        var channels: Channels = .{};
        try channels.connect(&fake, channel_id, 5);
        try std.testing.expectError(error.ChannelLocked, channels.connect(&fake, channel_id, 6));
        try std.testing.expectError(error.ChannelLocked, channels.disconnect(&fake, channel_id));
        try fake.expect_running(channel_id, 5);
    }
}

test "the GCLK reset frees every channel" {
    var fake: Fake = .{};
    var channels: Channels = .{};
    try channels.connect(&fake, channel_id, 6);
    fake.reset();
    channels.forget();
    try channels.connect(&fake, channel_id, 7);
    try fake.expect_running(channel_id, 7);
}

test "after a time-out the channel can still be turned off" {
    // Every wait of `connect` in turn. The last one follows the write that turns the channel on.
    for (0..3) |wait| {
        var fake: Fake = .{ .busy_at = wait };
        var channels: Channels = .{};
        try std.testing.expectError(error.Timeout, channels.connect(&fake, channel_id, 6));
        try channels.disconnect(&fake, channel_id);
        try std.testing.expect(!fake.channels[channel_id].written);
        try channels.connect(&fake, channel_id, 7);
    }
    for (0..3) |wait| {
        var fake: Fake = .{};
        var channels: Channels = .{};
        try channels.connect(&fake, channel_id, 6);
        fake.busy_at = wait;
        try std.testing.expectError(error.Timeout, channels.disconnect(&fake, channel_id));
        try channels.disconnect(&fake, channel_id);
        try std.testing.expect(!fake.channels[channel_id].written);
        try channels.connect(&fake, channel_id, 7);
    }
}
