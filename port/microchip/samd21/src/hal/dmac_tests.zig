//! Runs the channel state machine of dmac.zig on a model of the DMAC.
const std = @import("std");
const dmac = @import("dmac.zig");
const events = @import("events.zig");
const rules = @import("dmac_rules.zig");
const testing = std.testing;

const count = rules.channel_count;
const claimable = rules.claimable_count;

/// Applies `CHID` selection, enable protection, flag clearing and the event system. Every method is one register
/// access. The scheduled event runs before the access with its number, whatever the interrupt
/// mask is; an interrupt waits until interrupts are on.
const Model = struct {
    const Channel = struct {
        enabled: bool = false,
        /// Starts a block on an event only, and gives one at its end.
        in_ring: bool = false,
        /// Enabled, but the event that starts its block has not come.
        waits: bool = false,
        /// Has moved a block since its last reset.
        used: bool = false,
        /// The block in progress lost a beat.
        loses_block: bool = false,
        interrupts: bool = false,
        flags: dmac.Flags = .{ .transfer_error = false, .complete = false },
        priority: dmac.Priority = .level0,
        trigger: dmac.Trigger = .software,
    };
    const Fetch = struct { channel: u4, beats_left: u16 };
    const Event = union(enum) {
        complete: u4,
        bus_error: u4,
        /// A beat that does not end a block.
        beat: u4,
        /// For the block that a ring moves, if it moves one.
        half: u1,
        half_error: u1,
        half_beat: u1,
        /// The end of one half and at once of the other one.
        two_halves: u1,
        /// The DMAC reads the descriptor of the channel for its next beat. The beat comes after the access that follows.
        fetch: Fetch,
        /// This wait does not end any more.
        never: dmac.Wait,
        /// An interrupt of another peripheral.
        isr: *const fn (*Model) void,
    };

    controller: *Controller = undefined,
    masked: bool = false,
    in_handler: bool = false,
    line_enabled: bool = false,
    gate_open: bool = false,
    controller_enabled: bool = false,
    in_controller_reset: bool = false,
    descriptors: ?*const [count]rules.Descriptor = null,
    write_back: ?*[count]rules.Descriptor = null,
    selected: u4 = 0,
    channels: [count]Channel = @splat(.{}),
    active: ?u4 = null,
    in_channel_reset: bool = false,
    /// Not in the data sheet: after a bus error the DMAC names the failed channel as active, also after its reset.
    /// The next transfer that it serves, on any channel, completes without a copy and ends this state.
    loses_next: bool = false,
    fetched: ?Fetch = null,
    /// Seen on the chip: a channel that is disabled while the DMAC reads its descriptor is off at once, but the DMAC
    /// goes on naming it as active, also after a reset, until another channel is served. That the descriptor is
    /// written back then is the worst that the data sheet allows (DS 20.6.2.5), and was not seen.
    held: ?Fetch = null,
    /// Channels that were enabled while the DMAC still held their old descriptor. It would go on with that one.
    stale_starts: usize = 0,
    /// A block that has ended since the channel was enabled lost a beat.
    lost: [count]bool = @splat(false),
    requested: ?u4 = null,
    words: [2]*u32 = undefined,
    word_count: usize = 0,

    accesses: usize = 0,
    event_at: ?usize = null,
    event: Event = undefined,
    /// Follows the event, so many accesses later.
    then: ?struct { gap: usize, event: Event } = null,
    waiting_isr: ?*const fn (*Model) void = null,
    handler_entries: usize = 0,
    /// Every enabled channel ends at once while this is not 0.
    instant_completions: usize = 0,
    never: ?dmac.Wait = null,
    /// `never` is about this channel only.
    never_channel: ?u4 = null,

    event_gate_open: bool = false,
    event_clocks_requested: bool = false,
    event_channels: [event_channel_count]EventChannel = @splat(.{}),
    /// The event channel of each user, plus 1.
    event_users: [32]u5 = @splat(0),
    /// What the data sheet leaves open: whether an event for a channel that is not enabled starts it when it
    /// is enabled later.
    keeps_events: bool = false,
    kept_events: [rules.ring_channel_count]bool = @splat(false),
    taken_event_clock: ?u4 = null,
    event_clock_connections: usize = 0,
    /// Beats that a channel moved while it was waiting for its event.
    stray_beats: usize = 0,
    /// The block in progress of a channel was started by software.
    software_started: [rules.ring_channel_count]bool = @splat(false),
    /// Blocks that each ring has moved, its beats that a bus error cost, and its own bus errors.
    ended_halves: [rules.ring_count]usize = @splat(0),
    lost_beats: [rules.ring_count]usize = @splat(0),
    half_errors: [rules.ring_count]usize = @splat(0),
    /// So many blocks of rings end as soon as they begin.
    instant_halves: usize = 0,

    /// DS 24.6.
    const event_channel_count = 12;
    const EventChannel = struct { clocked: bool = false, generator: u7 = 0 };

    fn access(model: *Model) void {
        if (model.fetched) |fetch| {
            model.fetched = null;
            model.serve(fetch.channel);
        }
        if (model.event_at == model.accesses) {
            const event = model.event;
            if (model.then) |then| {
                model.schedule(1 + then.gap, then.event);
                model.then = null;
            } else model.event_at = null;
            model.run(event);
        }
        // A transfer of another channel in the event above comes before the requested one.
        if (model.requested) |channel| if (model.never != .channel_complete) {
            model.requested = null;
            model.end(channel, .complete);
            const descriptor = model.descriptors.?[channel];
            if (!model.lost[channel]) model.word(descriptor.destination).* = model.word(descriptor.source).*;
        };
        model.accesses += 1;
        model.service();
    }

    fn run(model: *Model, event: Event) void {
        switch (event) {
            .complete => |channel| model.end(channel, .complete),
            .bus_error => |channel| model.end(channel, .bus_error),
            .beat => |channel| model.serve(channel),
            .half => |ring| model.end_half(ring, .complete),
            .half_error => |ring| model.end_half(ring, .bus_error),
            .half_beat => |ring| if (model.moving(ring)) |channel| model.serve(channel),
            .two_halves => |ring| for (0..2) |_| model.end_half(ring, .complete),
            .fetch => |fetch| {
                const channel = model.channels[fetch.channel];
                if (channel.enabled and !channel.waits) model.fetched = fetch;
            },
            .never => |wait| model.never = wait,
            .isr => |isr| model.waiting_isr = isr,
        }
    }

    fn schedule(model: *Model, after: usize, event: Event) void {
        model.event_at = model.accesses + after;
        model.event = event;
    }

    const End = enum { complete, bus_error };

    /// The end of a block, unless the channel stopped first.
    fn end(model: *Model, channel: u4, how: End) void {
        const state = &model.channels[channel];
        if (!state.enabled or state.waits) return;
        model.write_held_back(channel);
        if (how == .bus_error) {
            state.enabled = false;
            state.flags.transfer_error = true;
            model.active = channel;
            model.loses_next = true;
            if (state.in_ring) model.half_errors[channel / 2] += 1;
            return;
        }
        model.serve(channel);
        model.lost[channel] = model.lost[channel] or state.loses_block;
        state.loses_block = false;
        state.used = true;
        state.flags.complete = true;
        state.enabled = false;
        if (!state.in_ring) return;
        model.ended_halves[channel / 2] += 1;
        for (model.event_channels, 0..) |route, number| {
            // DS Table 24-3.
            if (route.generator == 0x1e + @as(u7, channel)) model.signal(@intCast(number), .hardware);
        }
    }

    /// The channel of the ring that serves the triggers.
    fn moving(model: *const Model, ring: u1) ?u4 {
        const first = @as(u4, ring) * 2;
        var found: ?u4 = null;
        for ([_]u4{ first, first + 1 }) |channel| {
            const state = model.channels[channel];
            if (!state.enabled or !state.in_ring or state.waits) continue;
            if (found != null) @panic("both channels of a ring move beats");
            found = channel;
        }
        return found;
    }

    /// The last trigger of the block that the ring moves.
    fn end_half(model: *Model, ring: u1, how: End) void {
        const first = @as(u4, ring) * 2;
        for (model.channels[first..][0..2]) |state| {
            // Not in the data sheet: a channel that has moved a block and is enabled again without a reset does
            // not always wait.
            if (state.enabled and state.waits and state.used) model.stray_beats += 1;
        }
        if (model.moving(ring)) |channel| model.end(channel, how);
    }

    /// An event passes through an event channel (DS 24.6.2).
    fn signal(model: *Model, event_channel: u4, from: enum { hardware, software }) void {
        std.debug.assert(model.event_channels[event_channel].clocked and model.event_clocks_requested);
        for (model.event_users[0..rules.ring_channel_count], 0..) |number, user| {
            if (number != @as(u5, event_channel) + 1) continue;
            const channel = &model.channels[user];
            if (!channel.enabled) {
                model.kept_events[user] = model.keeps_events;
                continue;
            }
            if (!channel.waits) @panic("an event for a channel that moves a block");
            model.software_started[user] = from == .software;
            model.begin_half(@intCast(user));
        }
    }

    fn begin_half(model: *Model, channel: u4) void {
        const descriptor = model.descriptors.?[channel];
        // `EVOSEL` 1 is `BLOCK` (DS 20.10.1).
        std.debug.assert(descriptor.control.event_output == 1 and descriptor.next == 0);
        model.channels[channel].waits = false;
        if (model.instant_halves == 0) return;
        model.instant_halves -= 1;
        model.end(channel, .complete);
    }

    /// The DMAC moves a beat of the channel, or loses it.
    fn serve(model: *Model, channel: u4) void {
        const state = &model.channels[channel];
        if (!state.enabled or state.waits) return;
        model.write_held_back(channel);
        if (!model.loses_next) return;
        state.loses_block = true;
        if (state.in_ring) model.lost_beats[channel / 2] += 1;
        model.active = null;
        model.loses_next = false;
    }

    fn write_held_back(model: *Model, served: u4) void {
        const held = model.held orelse return;
        if (held.channel == served) return;
        model.held = null;
        const slot = &model.write_back.?[held.channel];
        slot.* = model.descriptors.?[held.channel];
        // DS 20.10.1.
        slot.control.valid = false;
        slot.count = held.beats_left;
    }

    /// The host's pointers do not fit into a descriptor.
    pub fn address_of(model: *Model, pointer: *u32) usize {
        model.words[model.word_count % 2] = pointer;
        defer model.word_count += 1;
        return word_base + 4 * (model.word_count % 2);
    }

    const word_base = 0x2000_4000;

    fn word(model: *Model, address: u32) *u32 {
        return model.words[(address - word_base) / 4];
    }

    fn line(model: *Model) bool {
        for (model.channels) |channel| {
            if (channel.interrupts and (channel.flags.complete or channel.flags.transfer_error)) return true;
        }
        return false;
    }

    fn service(model: *Model) void {
        if (model.masked or model.in_handler) return;
        model.in_handler = true;
        defer model.in_handler = false;
        if (model.waiting_isr) |isr| {
            model.waiting_isr = null;
            isr(model);
        }
        while (model.line_enabled and model.line()) {
            model.handler_entries += 1;
            model.controller.interrupt();
        }
    }

    pub const CriticalSection = struct {
        model: *Model,
        was_masked: bool,

        pub fn leave(cs: CriticalSection) void {
            cs.model.masked = cs.was_masked;
            cs.model.service();
        }
    };

    pub fn enter_critical_section(model: *Model) CriticalSection {
        model.access();
        defer model.masked = true;
        return .{ .model = model, .was_masked = model.masked };
    }

    pub fn barrier(_: *Model) void {}

    pub fn open_bus_gate(model: *Model) void {
        model.gate_open = true;
    }

    pub fn disable_controller(model: *Model) void {
        std.debug.assert(model.gate_open);
        model.access();
        model.controller_enabled = false;
    }

    pub fn reset_controller(model: *Model) void {
        model.access();
        // DS 20.6.2.2.
        if (model.controller_enabled) return;
        model.channels = @splat(.{});
        model.descriptors = null;
        model.in_controller_reset = true;
    }

    pub fn set_sections(model: *Model, base: *const [count]rules.Descriptor, write_back: *[count]rules.Descriptor) void {
        // DS 20.6.2.1. Both registers are enable-protected.
        std.debug.assert(!model.controller_enabled and !model.in_controller_reset);
        std.debug.assert(@intFromPtr(base) % 8 == 0 and @intFromPtr(write_back) % 8 == 0);
        model.access();
        model.descriptors = base;
        model.write_back = write_back;
    }

    pub fn set_quality_of_service(model: *Model) void {
        model.access();
    }

    pub fn enable_controller(model: *Model) void {
        model.access();
        std.debug.assert(model.descriptors != null);
        model.controller_enabled = true;
    }

    pub fn enable_interrupt_line(model: *Model) void {
        model.line_enabled = true;
    }

    pub fn reached(model: *Model, comptime event: dmac.Wait, channel: u4) bool {
        model.access();
        if (model.never_ends(event)) return false;
        switch (event) {
            .controller_disabled => return !model.controller_enabled,
            .controller_reset => model.in_controller_reset = false,
            .channel_disabled => return !model.channels[model.selected].enabled,
            .channel_written_back => return if (model.held) |held| held.channel != channel else model.active != channel,
            .channel_reset => model.in_channel_reset = false,
            .channel_complete => return model.channels[model.selected].flags.complete,
        }
        return true;
    }

    fn never_ends(model: *const Model, event: dmac.Wait) bool {
        return model.never == event and (model.never_channel orelse model.selected) == model.selected;
    }

    pub fn select_channel(model: *Model, channel: u4) void {
        model.access();
        model.selected = channel;
    }

    pub fn disable_channel(model: *Model) void {
        model.access();
        if (model.never_ends(.channel_disabled)) return;
        model.channels[model.selected].enabled = false;
        const fetch = model.fetched orelse return;
        if (fetch.channel == model.selected) model.held = fetch;
    }

    pub fn reset_channel(model: *Model) void {
        model.access();
        // DS 20.8.18.
        if (model.channels[model.selected].enabled) return;
        model.channels[model.selected] = .{};
        if (model.requested == model.selected) model.requested = null;
        model.in_channel_reset = true;
    }

    pub fn set_up_channel(model: *Model, priority: dmac.Priority, trigger: dmac.Trigger) void {
        model.access();
        const channel = &model.channels[model.selected];
        // DS 20.8.19, enable-protected.
        std.debug.assert(!channel.enabled and !model.in_channel_reset);
        channel.priority = priority;
        channel.trigger = trigger;
    }

    /// For the event input and output as well (DS 20.8.19).
    pub fn set_up_ring_channel(model: *Model, priority: dmac.Priority, trigger: dmac.Trigger) void {
        model.set_up_channel(priority, trigger);
        std.debug.assert(model.selected < rules.ring_channel_count);
        model.channels[model.selected].in_ring = true;
    }

    pub fn open_event_gate(model: *Model) void {
        model.event_gate_open = true;
    }

    pub fn request_event_clocks(model: *Model) void {
        std.debug.assert(model.event_gate_open);
        model.access();
        model.event_clocks_requested = true;
    }

    pub fn connect_event_clock(model: *Model, event_channel: u4) error{ChannelInUse}!void {
        std.debug.assert(model.event_gate_open);
        model.access();
        if (model.taken_event_clock == event_channel) return error.ChannelInUse;
        model.event_channels[event_channel].clocked = true;
        model.event_clock_connections += 1;
    }

    pub fn connect_event_user(model: *Model, user: u5, event_channel: u4) void {
        model.access();
        // The infrared receiver has the first one.
        std.debug.assert(event_channel != 0);
        model.event_users[user] = @as(u5, event_channel) + 1;
    }

    pub fn connect_event_generator(model: *Model, event_channel: u4, generator: u7) void {
        model.access();
        std.debug.assert(event_channel != 0);
        model.event_channels[event_channel].generator = generator;
        var has_user = false;
        for (model.event_users, 0..) |number, user| {
            if (number != @as(u5, event_channel) + 1) continue;
            has_user = true;
            // Seen on the chip: nothing of an old event is left if both channels are reset before this.
            const first = user / 2 * 2;
            for (model.channels[first..][0..2]) |channel| {
                if (channel.enabled or channel.used) break;
            } else model.kept_events[user] = false;
        }
        // DS 24.6.2.3.
        std.debug.assert(has_user);
    }

    pub fn send_event(model: *Model, event_channel: u4) void {
        model.access();
        model.signal(event_channel, .software);
    }

    pub fn enable_channel_interrupts(model: *Model) void {
        model.access();
        model.channels[model.selected].interrupts = true;
    }

    pub fn enable_channel(model: *Model) void {
        model.access();
        std.debug.assert(model.controller_enabled);
        std.debug.assert(model.descriptors.?[model.selected].next == 0);
        const channel = &model.channels[model.selected];
        std.debug.assert(!channel.flags.complete and !channel.flags.transfer_error);
        std.debug.assert(model.descriptors.?[model.selected].control.valid);
        channel.enabled = true;
        if (model.held) |held| model.stale_starts += @intFromBool(held.channel == model.selected);
        model.lost[model.selected] = false;
        if (channel.in_ring) {
            channel.waits = true;
            if (model.kept_events[model.selected]) {
                model.kept_events[model.selected] = false;
                model.software_started[model.selected] = false;
                model.begin_half(model.selected);
            }
            return;
        }
        if (model.instant_completions > 0) {
            model.instant_completions -= 1;
            model.end(model.selected, .complete);
        }
    }

    pub fn request_beat(model: *Model, channel: u4) void {
        model.access();
        std.debug.assert(model.channels[channel].enabled and model.channels[channel].trigger == .software);
        model.requested = channel;
    }

    pub fn channel_flags(model: *Model) dmac.Flags {
        model.access();
        return model.channels[model.selected].flags;
    }

    pub fn pending_interrupt(model: *Model) struct { u4, dmac.Flags } {
        model.access();
        for (model.channels, 0..) |channel, number| {
            if (channel.interrupts and (channel.flags.complete or channel.flags.transfer_error))
                return .{ @intCast(number), channel.flags };
        }
        // DS 20.8.10. The number is 0, and the data sheet does not say whose flags show.
        return .{ 0, model.channels[0].flags };
    }

    pub fn clear_flags(model: *Model, channel: u4, flags: dmac.Flags) void {
        model.access();
        const pending = &model.channels[channel].flags;
        if (flags.complete) pending.complete = false;
        if (flags.transfer_error) pending.transfer_error = false;
    }
};

const Controller = dmac.Controller(*Model);

const Bench = struct {
    model: Model = .{},
    controller: Controller = undefined,

    fn init(bench: *Bench) void {
        bench.controller = .{ .io = &bench.model };
        bench.model.controller = &bench.controller;
    }

    fn claim(bench: *Bench) !u4 {
        return bench.controller.claim();
    }

    /// Runs a ring for so many halves, each with its interrupt, and expects that none is missing.
    fn run_halves(bench: *Bench, halves: *Halves, number: usize) !void {
        for (0..number) |_| {
            const ends = halves.ends;
            bench.model.end_half(halves.ring, .complete);
            bench.model.service();
            try testing.expectEqual(ends + 1, halves.ends);
        }
        try bench.expect_running(halves.ring);
        try testing.expectEqual(0, halves.bus_errors);
    }

    /// One channel moves beats and the other one waits for its turn.
    fn expect_running(bench: *Bench, ring: u1) !void {
        const first = @as(u4, ring) * 2;
        const channel = bench.model.moving(ring) orelse return error.TestUnexpectedResult;
        try testing.expect(bench.model.channels[first + (first + 1 - channel)].enabled);
        try bench.expect_phase(ring, .running);
    }

    fn expect_off(bench: *Bench, ring: u1) !void {
        const first = @as(u4, ring) * 2;
        for (bench.model.channels[first..][0..2]) |channel| {
            try testing.expect(!channel.enabled and !channel.flags.complete and !channel.flags.transfer_error);
        }
        try bench.expect_phase(ring, .idle);
    }

    fn expect_phase(bench: *Bench, ring: u1, phase: rules.Phase) !void {
        const first = @as(u4, ring) * 2;
        try testing.expectEqual([2]rules.Phase{ phase, phase }, bench.controller.phases[first..][0..2].*);
    }

    /// The transfer that runs on the channel ends with a copy and with `.done`.
    fn expect_copy(bench: *Bench, channel: u4) !void {
        bench.model.end(channel, .complete);
        try testing.expect(!bench.model.lost[channel]);
        try testing.expectEqual(.done, bench.controller.poll(channel));
    }
};

fn transfer(length: usize, on_done: ?dmac.Callback) dmac.Transfer {
    return .{
        .source = .{ .increment = 0x2000_0000 },
        .destination = .{ .fixed = 0x4200_1428 },
        .beat = .byte,
        .count = length,
        .trigger = .sercom_transmit(3),
        .priority = .level1,
        .on_done = on_done,
    };
}

const Results = struct {
    done: usize = 0,
    bus_errors: usize = 0,

    fn callback(results: *Results) dmac.Callback {
        return .{ .function = on_done, .context = results };
    }

    fn on_done(context: ?*anyopaque, result: dmac.Result) void {
        const results: *Results = @ptrCast(@alignCast(context.?));
        results.add(result);
    }

    fn add(results: *Results, result: dmac.Result) void {
        switch (result) {
            .done => results.done += 1,
            .bus_error => results.bus_errors += 1,
        }
    }
};

test "trigger numbers" {
    // DS 20.8.19.
    try testing.expectEqual(0x01, @backingInt(dmac.Trigger.sercom_receive(0)));
    try testing.expectEqual(0x02, @backingInt(dmac.Trigger.sercom_transmit(0)));
    try testing.expectEqual(0x0b, @backingInt(dmac.Trigger.sercom_receive(5)));
    try testing.expectEqual(0x0c, @backingInt(dmac.Trigger.sercom_transmit(5)));
}

test "claims run from the highest channel until none is left, and resume after a release" {
    var bench: Bench = .{};
    bench.init();
    // An image that started without a reset inherits a running controller.
    bench.model.controller_enabled = true;
    for (0..claimable) |i| try testing.expectEqual(count - 1 - i, try bench.claim());
    try testing.expectError(error.NoChannel, bench.claim());
    bench.controller.release(5);
    try testing.expectEqual(5, try bench.claim());
    try testing.expectError(error.NoChannel, bench.claim());
}

test "a controller that does not stop or reset gives no channel, and a retry works" {
    for ([_]dmac.Wait{ .controller_disabled, .controller_reset }) |event| {
        var bench: Bench = .{};
        bench.init();
        bench.model.never = event;
        try testing.expectError(error.Timeout, bench.claim());
        try testing.expect(!bench.model.controller_enabled and bench.model.accesses < 1_100);
        bench.model.never = null;
        try testing.expectEqual(11, try bench.claim());
        try testing.expect(bench.model.controller_enabled);
    }
}

test "start checks the length and writes the channel's own settings" {
    var bench: Bench = .{};
    bench.init();
    const channel = try bench.claim();
    try testing.expectError(error.InvalidLength, bench.controller.start(channel, transfer(0, null)));
    try testing.expectError(error.InvalidLength, bench.controller.start(channel, transfer(65536, null)));
    try testing.expect(!bench.model.channels[channel].enabled);
    try bench.controller.start(channel, transfer(7, null));
    const state = bench.model.channels[channel];
    try testing.expect(state.enabled and !state.interrupts);
    try testing.expectEqual(dmac.Priority.level1, state.priority);
    try testing.expectEqual(0x08, @backingInt(state.trigger));
    try testing.expectEqual(7, bench.model.descriptors.?[channel].count);
    try testing.expectEqual(0x2000_0007, bench.model.descriptors.?[channel].source);
}

const Operation = enum { poll, stop, start_other, stop_other };

/// Runs one operation with the event before each of its register accesses in turn, and once after
/// the last. Returns false when the event no longer falls into the operation.
fn run_with_event(operation: Operation, how: enum { complete, bus_error }, with_callback: bool, after: usize) !bool {
    var bench: Bench = .{};
    bench.init();
    const channel = try bench.claim();
    const other = try bench.claim();
    if (operation == .stop_other) try bench.controller.start(other, transfer(3, null));
    var results: Results = .{};
    var polled: Results = .{};
    try bench.controller.start(channel, transfer(5, if (with_callback) results.callback() else null));

    bench.model.schedule(after, if (how == .complete) .{ .complete = channel } else .{ .bus_error = channel });
    switch (operation) {
        .poll => if (bench.controller.poll(channel)) |result| polled.add(result),
        .stop => try bench.controller.stop(channel),
        .start_other => try bench.controller.start(other, transfer(3, null)),
        .stop_other => try bench.controller.stop(other),
    }
    const inside = bench.model.event_at == null;
    const stopped_with = results;
    if (!inside) {
        bench.model.event_at = null;
        bench.model.end(channel, if (how == .complete) .complete else .bus_error);
        bench.model.service();
    }
    for (0..3) |_| {
        if (bench.controller.poll(channel)) |result| polled.add(result);
    }

    if (operation == .stop) {
        // The result came before the stop, or the stop dropped it. None comes later.
        try testing.expectEqual(stopped_with, results);
        try testing.expectEqual(0, polled.done + polled.bus_errors);
        try testing.expect(results.done + results.bus_errors <= 1);
    } else {
        const taken = if (with_callback) results else polled;
        const wanted: Results = if (how == .complete) .{ .done = 1 } else .{ .bus_errors = 1 };
        try testing.expectEqual(wanted, taken);
        if (operation == .start_other) try testing.expect(bench.model.channels[other].enabled);
    }
    try testing.expectEqual(.idle, bench.controller.phases[channel]);
    const flags = bench.model.channels[channel].flags;
    try testing.expect(!flags.complete and !flags.transfer_error);
    // The channel serves the next owner.
    try bench.controller.start(channel, transfer(9, null));
    try testing.expectEqual(9, bench.model.descriptors.?[channel].count);
    try bench.expect_copy(channel);
    return inside;
}

test "an end before, inside and after an operation gives one result" {
    inline for (@typeInfo(Operation).@"enum".field_names) |name| {
        for ([_]bool{ false, true }) |with_callback| {
            inline for (.{ .complete, .bus_error }) |how| {
                var after: usize = 0;
                while (try run_with_event(@field(Operation, name), how, with_callback, after)) after += 1;
                try testing.expect(after > 0);
            }
        }
    }
}

const Recovery = enum { handler, poll, stop, start_other };

/// Two channels run. One gets a bus error, and the other's transfer ends some accesses later. Returns
/// false when the operation was over before that.
fn run_with_victim(recovery: Recovery, polls: bool, fails_first: bool, gap: usize) !bool {
    var bench: Bench = .{};
    bench.init();
    // The handler takes the lower channel first, and the claims run downward.
    const high = try bench.claim();
    const low = try bench.claim();
    const failing, const victim = if (fails_first) .{ low, high } else .{ high, low };
    const other = try bench.claim();
    var failed: Results = .{};
    var results: Results = .{};
    try bench.controller.start(failing, transfer(5, if (recovery == .handler) failed.callback() else null));
    try bench.controller.start(victim, transfer(5, if (polls) null else results.callback()));

    bench.model.schedule(0, .{ .bus_error = failing });
    bench.model.then = .{ .gap = gap, .event = .{ .complete = victim } };
    bench.model.access();
    switch (recovery) {
        .handler => {},
        .poll => if (bench.controller.poll(failing)) |result| failed.add(result),
        .stop => try bench.controller.stop(failing),
        .start_other => try bench.controller.start(other, transfer(3, null)),
    }
    if (polls) {
        if (bench.controller.poll(victim)) |result| results.add(result);
    }
    const inside = bench.model.event_at == null;
    while (bench.model.event_at != null) bench.model.access();
    for ([_]struct { u4, *Results }{ .{ victim, &results }, .{ failing, &failed } }) |owner| {
        if (bench.controller.poll(owner[0])) |result| owner[1].add(result);
    }

    if (recovery != .stop) try testing.expectEqual(Results{ .bus_errors = 1 }, failed);
    try testing.expectEqual(1, results.done + results.bus_errors);
    if (bench.model.lost[victim]) try testing.expectEqual(1, results.bus_errors);
    // The transfer that ends after the recovery is good.
    if (!inside and recovery != .start_other) try testing.expectEqual(1, results.done);
    if (recovery == .start_other) {
        bench.model.end(other, .complete);
        const result = bench.controller.poll(other);
        if (bench.model.lost[other]) try testing.expectEqual(.bus_error, result);
    }
    for ([_]u4{ victim, failing, other }) |channel| {
        try bench.controller.start(channel, transfer(4, null));
        try bench.expect_copy(channel);
    }
    return inside;
}

test "a transfer that a bus error on another channel made the DMAC lose is not reported as done" {
    for ([_]bool{ false, true }) |polls| {
        for ([_]bool{ false, true }) |fails_first| {
            inline for (@typeInfo(Recovery).@"enum".field_names) |name| {
                var gap: usize = 0;
                while (try run_with_victim(@field(Recovery, name), polls, fails_first, gap)) gap += 1;
                try testing.expect(gap > 0);
            }
        }
    }
}

/// Of the channel that gets the bus error.
const Failure = enum { polled, stopped, handled };

/// A ring and a channel run, and the channel gets a bus error. The ring's next event comes some accesses
/// later, while the program takes care of the error. Returns false when that was over before.
fn run_ring_with_error(failure: Failure, next: Model.Event, gap: usize) !bool {
    var bench: Bench = .{};
    bench.init();
    const channel = try bench.claim();
    const ring = try bench.controller.claim_ring();
    var halves: Halves = .{ .controller = &bench.controller };
    var results: Results = .{};
    try bench.controller.start_ring(ring, stream(5, &halves));
    try bench.controller.start(channel, transfer(5, if (failure == .handled) results.callback() else null));

    bench.model.schedule(0, .{ .bus_error = channel });
    bench.model.then = .{ .gap = gap, .event = next };
    bench.model.access();
    switch (failure) {
        .polled => if (bench.controller.poll(channel)) |result| results.add(result),
        .stopped => try bench.controller.stop(channel),
        .handled => {},
    }
    const inside = bench.model.event_at == null;
    while (bench.model.event_at != null) bench.model.access();
    if (failure != .stopped) try testing.expectEqual(Results{ .bus_errors = 1 }, results);
    // The model asserts in `on_half` that no half counts as ended without all of its beats.
    for (0..3) |_| {
        bench.model.end_half(ring, .complete);
        bench.model.service();
    }
    if (bench.model.lost_beats[ring] != 0) try testing.expectEqual(1, halves.bus_errors);
    // After the recovery nothing is lost.
    if (!inside) try testing.expectEqual(0, halves.bus_errors);
    try testing.expect(halves.bus_errors <= 1);
    if (halves.bus_errors == 0) try bench.expect_running(ring) else try bench.expect_off(ring);

    try bench.controller.stop_ring(ring);
    halves = .{ .controller = &bench.controller };
    try bench.controller.start_ring(ring, stream(5, &halves));
    try bench.controller.start(channel, transfer(4, null));
    try bench.expect_copy(channel);
    try bench.run_halves(&halves, 3);
    return inside;
}

test "a ring that a bus error on another channel can have cost a beat ends with a bus error" {
    for ([_]Model.Event{ .{ .half = 0 }, .{ .half_beat = 0 }, .{ .two_halves = 0 } }) |next| {
        for ([_]Failure{ .polled, .stopped, .handled }) |failure| {
            var gap: usize = 0;
            while (try run_ring_with_error(failure, next, gap)) gap += 1;
            try testing.expect(gap > 0);
        }
    }
}

test "a bus error on one ring while the other one and a channel run" {
    for ([_]u1{ 0, 1 }) |failing| {
        for ([_]bool{ false, true }) |stops| {
            var clean: usize = 0;
            var costly: usize = 0;
            // The other ring's beat comes before, during or after the recovery.
            for (0..80) |gap| {
                var bench: Bench = .{};
                bench.init();
                const channel = try bench.claim();
                var halves: [2]Halves = .{ .{ .controller = &bench.controller }, .{ .controller = &bench.controller, .ring = 1 } };
                for (&halves) |*ring| {
                    _ = try bench.controller.claim_ring();
                    try bench.controller.start_ring(ring.ring, stream(5, ring));
                }
                var results: Results = .{};
                try bench.controller.start(channel, transfer(5, results.callback()));
                bench.model.line_enabled = !stops;
                bench.model.end_half(failing, .bus_error);
                bench.model.schedule(gap, .{ .half_beat = 1 - failing });
                if (stops) try bench.controller.stop_ring(failing) else bench.model.service();
                bench.model.line_enabled = true;
                try testing.expectEqual(@intFromBool(!stops), halves[failing].bus_errors);
                try bench.expect_off(failing);
                while (bench.model.event_at != null) bench.model.access();

                // The channel that waited through all of it.
                bench.model.end(channel, .complete);
                bench.model.service();
                try testing.expectEqual(1, results.done + results.bus_errors);
                if (bench.model.lost[channel]) try testing.expectEqual(1, results.bus_errors);
                const other = &halves[1 - failing];
                for (0..2) |_| {
                    bench.model.end_half(other.ring, .complete);
                    bench.model.service();
                }
                try testing.expectEqual(@min(bench.model.lost_beats[other.ring], 1), other.bus_errors);
                try testing.expectEqual(@as(usize, if (other.bus_errors == 1) 0 else 2), other.ends);
                if (other.bus_errors == 1) costly += 1 else clean += 1;

                try bench.controller.stop_ring(other.ring);
                for (&halves) |*ring| {
                    ring.* = .{ .controller = &bench.controller, .ring = ring.ring };
                    try bench.controller.start_ring(ring.ring, stream(5, ring));
                }
                try bench.controller.start(channel, transfer(4, null));
                try bench.expect_copy(channel);
                for (&halves) |*ring| try bench.run_halves(ring, 3);
            }
            try testing.expect(clean > 0 and costly > 0);
        }
    }
}

test "a second bus error does not hide what the first one cost while its recovery has failed" {
    for ([_]Failure{ .polled, .stopped, .handled }) |failure| {
        var bench: Bench = .{};
        bench.init();
        const first = try bench.claim();
        const failing = try bench.claim();
        const channel = try bench.claim();
        const ring = try bench.controller.claim_ring();
        var halves: Halves = .{ .controller = &bench.controller };
        try bench.controller.start_ring(ring, stream(5, &halves));
        var results: Results = .{};
        try bench.controller.start(first, transfer(5, null));
        try bench.controller.start(failing, transfer(5, if (failure == .handled) results.callback() else null));
        try bench.controller.start(channel, transfer(5, null));

        bench.model.never = .channel_complete;
        bench.model.end(first, .bus_error);
        try testing.expectEqual(.bus_error, bench.controller.poll(first));
        try testing.expectEqual(.stuck, bench.controller.phases[first]);
        bench.model.never = null;
        bench.model.serve(bench.model.moving(ring).?);
        try testing.expectEqual(1, bench.model.lost_beats[ring]);

        bench.model.end(failing, .bus_error);
        switch (failure) {
            .polled => try testing.expectEqual(.bus_error, bench.controller.poll(failing)),
            .stopped => try bench.controller.stop(failing),
            .handled => bench.model.service(),
        }
        // Only the DMAC knows which one it was.
        bench.model.end(channel, .complete);
        try testing.expectEqual(.bus_error, bench.controller.poll(channel));
        bench.model.end_half(ring, .complete);
        bench.model.service();
        try testing.expectEqual(1, halves.bus_errors);
        try testing.expectEqual(0, halves.ends);

        halves = .{ .controller = &bench.controller };
        try bench.controller.stop(first);
        try bench.controller.start_ring(ring, stream(5, &halves));
        try bench.controller.start(channel, transfer(5, null));
        try bench.expect_copy(channel);
        try bench.run_halves(&halves, 3);
    }
}

test "a ring that recovers from an earlier bus error in its start has its own descriptors" {
    var bench: Bench = .{};
    bench.init();
    const failing = try bench.claim();
    const ring = try bench.controller.claim_ring();
    var halves: Halves = .{ .controller = &bench.controller };
    try bench.controller.start(failing, transfer(5, null));
    bench.model.never = .channel_complete;
    bench.model.end(failing, .bus_error);
    try testing.expectEqual(.bus_error, bench.controller.poll(failing));
    bench.model.never = null;
    try bench.controller.start_ring(ring, stream(5, &halves));
    for (0..2) |half| {
        const end: u32 = @intCast(0x2000_1000 + 10 * (half + 1));
        try testing.expectEqual(end, bench.model.descriptors.?[half].source);
        try testing.expectEqual(5, bench.model.descriptors.?[half].count);
    }
    try bench.run_halves(&halves, 3);
}

test "a poll sees a ring's bus error before the handler does" {
    // Also after a pause, with either half next.
    for (0..6) |case| {
        var bench: Bench = .{};
        bench.init();
        const channel = try bench.claim();
        const ring = try bench.controller.claim_ring();
        var halves: Halves = .{ .controller = &bench.controller };
        try bench.controller.start_ring(ring, stream(5, &halves));
        try bench.controller.start(channel, transfer(5, null));
        try bench.run_halves(&halves, case % 3);
        const cs = bench.model.enter_critical_section();
        if (case >= 3) {
            for (0..2) |_| bench.model.end_half(ring, .complete);
            cs.leave();
            _ = bench.model.enter_critical_section();
        }
        bench.model.end_half(ring, .bus_error);
        bench.model.end(channel, .complete);
        try testing.expect(bench.model.lost[channel]);
        try testing.expectEqual(.bus_error, bench.controller.poll(channel));
        cs.leave();
        try testing.expectEqual(1, halves.bus_errors);
    }
}

test "the handler notes a bus error on a stuck channel" {
    var bench: Bench = .{};
    bench.init();
    const channel = try bench.claim();
    const other = try bench.claim();
    var results: Results = .{};
    try bench.controller.start(channel, transfer(5, results.callback()));
    try bench.controller.start(other, transfer(5, null));
    bench.model.never = .channel_disabled;
    try testing.expectError(error.Timeout, bench.controller.stop(channel));
    bench.model.end(channel, .bus_error);
    bench.model.service();
    try testing.expect(!bench.model.line());
    bench.model.end(other, .complete);
    try testing.expect(bench.model.lost[other]);
    try testing.expectEqual(.bus_error, bench.controller.poll(other));
    try testing.expectEqual(Results{}, results);
    bench.model.never = null;
    try bench.controller.stop(channel);
    try bench.controller.start(other, transfer(5, null));
    try bench.expect_copy(other);
}

test "both flags at once are an error" {
    var bench: Bench = .{};
    bench.init();
    const channel = try bench.claim();
    try bench.controller.start(channel, transfer(5, null));
    bench.model.channels[channel].flags = .{ .transfer_error = true, .complete = true };
    try testing.expectEqual(.bus_error, bench.controller.poll(channel));
    try testing.expectEqual(null, bench.controller.poll(channel));
}

test "an invalid descriptor leaves the channel enabled, and the error path stops it" {
    var bench: Bench = .{};
    bench.init();
    const channel = try bench.claim();
    try bench.controller.start(channel, transfer(5, null));
    bench.model.channels[channel].flags.transfer_error = true;
    try testing.expectEqual(.bus_error, bench.controller.poll(channel));
    try testing.expect(!bench.model.channels[channel].enabled);
    // The DMAC has lost nothing here.
    try bench.controller.start(channel, transfer(5, null));
    try bench.expect_copy(channel);
}

const Repeater = struct {
    controller: *Controller,
    channel: u4,
    remaining: usize,
    results: usize = 0,

    fn callback(repeater: *Repeater) dmac.Callback {
        return .{ .function = on_done, .context = repeater };
    }

    fn on_done(context: ?*anyopaque, result: dmac.Result) void {
        const repeater: *Repeater = @ptrCast(@alignCast(context.?));
        testing.expectEqual(.done, result) catch @panic("wrong result");
        repeater.results += 1;
        if (repeater.remaining == 0) return;
        repeater.remaining -= 1;
        repeater.controller.start(repeater.channel, transfer(4, repeater.callback())) catch @panic("no restart");
    }
};

test "a callback starts its own channel again, from poll and from the handler" {
    for ([_]bool{ false, true }) |from_handler| {
        var bench: Bench = .{};
        bench.init();
        const channel = try bench.claim();
        var repeater: Repeater = .{ .controller = &bench.controller, .channel = channel, .remaining = 2 };
        bench.model.line_enabled = from_handler;
        try bench.controller.start(channel, transfer(4, repeater.callback()));
        for (0..3) |i| {
            try testing.expect(bench.model.channels[channel].enabled);
            bench.model.end(channel, .complete);
            if (from_handler) {
                bench.model.service();
                try testing.expectEqual(null, bench.controller.poll(channel));
            } else {
                // The result belongs to the block that ended, although the next one runs.
                try testing.expectEqual(.done, bench.controller.poll(channel));
            }
            try testing.expectEqual(i + 1, repeater.results);
        }
        try testing.expect(!bench.model.channels[channel].enabled);
        try testing.expectEqual(.idle, bench.controller.phases[channel]);
    }
}

test "a channel that ends at once leaves the handler after its limit" {
    var bench: Bench = .{};
    bench.init();
    const channel = try bench.claim();
    const restarts = dmac.results_per_interrupt + 5;
    var repeater: Repeater = .{ .controller = &bench.controller, .channel = channel, .remaining = restarts };
    bench.model.instant_completions = restarts + 1;
    try bench.controller.start(channel, transfer(4, repeater.callback()));
    try testing.expectEqual(restarts + 1, repeater.results);
    try testing.expectEqual(2, bench.model.handler_entries);
}

test "an interrupt with no flag, or with a polled channel's flag, takes nothing" {
    var bench: Bench = .{};
    bench.init();
    const channel = try bench.claim();
    // INTPEND names its first channel without a pending interrupt.
    const ring = try bench.controller.claim_ring();
    var halves: Halves = .{ .controller = &bench.controller, .ring = ring };
    bench.controller.interrupt();
    try bench.controller.start_ring(ring, stream(5, &halves));
    try bench.controller.start(channel, transfer(4, null));
    bench.model.end(channel, .complete);
    bench.controller.interrupt();
    try testing.expectEqual(.done, bench.controller.poll(channel));
    try testing.expectEqual(0, halves.calls);
}

const Intruder = struct {
    var channel: u4 = undefined;

    fn isr(model: *Model) void {
        var settings = transfer(11, null);
        settings.priority = .level3;
        settings.trigger = .sercom_receive(5);
        model.controller.start(channel, settings) catch @panic("start in the interrupt failed");
    }
};

test "an interrupt that starts a transfer between any two accesses disturbs nothing" {
    inline for (.{ .start, .poll, .stop }) |operation| {
        var after: usize = 0;
        while (true) : (after += 1) {
            var bench: Bench = .{};
            bench.init();
            const channel = try bench.claim();
            Intruder.channel = try bench.claim();
            if (operation != .start) try bench.controller.start(channel, transfer(5, null));
            bench.model.schedule(after, .{ .isr = Intruder.isr });
            switch (operation) {
                .start => try bench.controller.start(channel, transfer(5, null)),
                .poll => try testing.expectEqual(null, bench.controller.poll(channel)),
                .stop => try bench.controller.stop(channel),
                else => comptime unreachable,
            }
            if (bench.model.event_at != null) break;

            const own = bench.model.channels[channel];
            const intruder = bench.model.channels[Intruder.channel];
            try testing.expectEqual(operation != .stop, own.enabled);
            if (operation != .stop) {
                try testing.expectEqual(dmac.Priority.level1, own.priority);
                try testing.expectEqual(dmac.Trigger.sercom_transmit(3), own.trigger);
            }
            try testing.expect(intruder.enabled);
            try testing.expectEqual(dmac.Priority.level3, intruder.priority);
            try testing.expectEqual(dmac.Trigger.sercom_receive(5), intruder.trigger);
            try testing.expectEqual(11, bench.model.descriptors.?[Intruder.channel].count);
        }
        try testing.expect(after > 0);
    }
}

test "a channel that does not stop is stuck until a stop succeeds" {
    for ([_]dmac.Wait{ .channel_disabled, .channel_written_back, .channel_reset }) |event| {
        for ([_]bool{ false, true }) |in_start| {
            var bench: Bench = .{};
            bench.init();
            const channel = try bench.claim();
            var results: Results = .{};
            if (!in_start) try bench.controller.start(channel, transfer(5, results.callback()));
            const before = bench.model.accesses;
            bench.model.never = event;
            if (in_start) {
                try testing.expectError(error.Timeout, bench.controller.start(channel, transfer(5, results.callback())));
            } else {
                try testing.expectError(error.Timeout, bench.controller.stop(channel));
            }
            try testing.expect(bench.model.accesses - before < 1_100);
            try testing.expectError(error.Timeout, bench.controller.stop(channel));
            // The block can still end. Its interrupt is cleared, and nobody hears of it.
            bench.model.end(channel, .complete);
            bench.model.service();
            try testing.expect(!bench.model.line());
            try testing.expectEqual(null, bench.controller.poll(channel));
            try testing.expectError(error.Timeout, bench.controller.start(channel, transfer(5, null)));

            bench.model.never = null;
            try testing.expectError(error.Timeout, bench.controller.start(channel, transfer(5, null)));
            try bench.controller.stop(channel);
            try testing.expectEqual(Results{}, results);
            try bench.controller.start(channel, transfer(6, null));
            bench.model.end(channel, .complete);
            try testing.expectEqual(.done, bench.controller.poll(channel));
        }
    }
}

test "a channel that does not recover from a bus error is stuck until a stop succeeds" {
    for ([_]dmac.Wait{ .channel_disabled, .channel_reset, .channel_complete }) |event| {
        for ([_]bool{ false, true }) |in_stop| {
            var bench: Bench = .{};
            bench.init();
            const channel = try bench.claim();
            const other = try bench.claim();
            var results: Results = .{};
            try bench.controller.start(channel, transfer(5, results.callback()));
            bench.model.never = event;
            const expected: Results = .{ .bus_errors = @intFromBool(!in_stop) };
            if (in_stop) {
                // The handler cannot run before the stop finds the error.
                bench.model.line_enabled = false;
                bench.model.end(channel, .bus_error);
                try testing.expectError(error.Timeout, bench.controller.stop(channel));
                bench.model.line_enabled = true;
            } else {
                bench.model.end(channel, .bus_error);
                bench.model.service();
            }
            try testing.expectEqual(expected, results);
            try testing.expectError(error.Timeout, bench.controller.start(channel, transfer(5, null)));
            try testing.expectError(error.Timeout, bench.controller.stop(channel));
            // Its transfer would be lost.
            try testing.expectError(error.Timeout, bench.controller.start(other, transfer(5, null)));
            bench.model.never = null;
            try bench.controller.stop(channel);
            try testing.expectEqual(expected, results);
            for ([_]u4{ other, channel }) |next| {
                if (next == other) try bench.controller.stop(other);
                try bench.controller.start(next, transfer(5, null));
                try bench.expect_copy(next);
            }
        }
    }
}

test "a start that has to recover from the bus error of a stuck channel starts its own channel" {
    var bench: Bench = .{};
    bench.init();
    const failing = try bench.claim();
    const other = try bench.claim();
    try bench.controller.start(failing, transfer(5, null));
    bench.model.never = .channel_complete;
    bench.model.end(failing, .bus_error);
    try testing.expectEqual(.bus_error, bench.controller.poll(failing));
    try testing.expectEqual(.stuck, bench.controller.phases[failing]);
    bench.model.never = null;
    try bench.controller.start(other, transfer(7, null));
    try bench.expect_copy(other);
}

test "a stuck channel's bus error makes the results of the others doubtful until it recovers" {
    for ([_]dmac.Wait{ .channel_disabled, .channel_complete }) |event| {
        var bench: Bench = .{};
        bench.init();
        const channel = try bench.claim();
        const other = try bench.claim();
        try bench.controller.start(channel, transfer(5, null));
        try bench.controller.start(other, transfer(5, null));
        bench.model.never = event;
        if (event == .channel_disabled) {
            // The error comes after the failed stop, and nobody asks for it.
            try testing.expectError(error.Timeout, bench.controller.stop(channel));
            bench.model.end(channel, .bus_error);
        } else {
            bench.model.end(channel, .bus_error);
            try testing.expectEqual(.bus_error, bench.controller.poll(channel));
        }
        bench.model.end(other, .complete);
        try testing.expect(bench.model.lost[other]);
        try testing.expectEqual(.bus_error, bench.controller.poll(other));
        bench.model.never = null;
        try bench.controller.stop(channel);
        try bench.controller.start(other, transfer(5, null));
        try bench.expect_copy(other);
    }
}

const Stopper = enum { stop, stop_twice_after_a_hang };

/// The DMAC reads the channel's descriptor before one of the accesses of a stop. Returns false when the stop was
/// over before that.
fn run_with_fetch(beats_left: u16, how: Stopper, others_run: bool, after: usize, held: *usize) !bool {
    var bench: Bench = .{};
    bench.init();
    const channel = try bench.claim();
    const other = try bench.claim();
    try bench.controller.start(channel, transfer(8, null));
    if (others_run) try bench.controller.start(other, transfer(5, null));
    bench.model.schedule(after, .{ .fetch = .{ .channel = channel, .beats_left = beats_left } });
    if (how == .stop_twice_after_a_hang) {
        bench.model.never = .channel_complete;
        const before = bench.model.accesses;
        bench.controller.stop(channel) catch |err| {
            try testing.expectEqual(error.Timeout, err);
            try testing.expect(bench.model.held != null and bench.model.accesses - before < 1_100);
            try testing.expectError(error.Timeout, bench.controller.start(channel, transfer(4, null)));
            try testing.expectError(error.Timeout, bench.controller.stop(channel));
            held.* += 1;
        };
        bench.model.never = null;
    }
    const written = bench.model.write_back.?[channel];
    try bench.controller.stop(channel);
    const inside = bench.model.event_at == null;
    bench.model.event_at = null;
    if (!std.meta.eql(written, bench.model.write_back.?[channel])) held.* += 1;

    // Nothing of the old transfer is left for the next one.
    try testing.expectEqual(null, bench.model.held);
    try testing.expectEqual(Model.Channel{}, bench.model.channels[channel]);
    if (others_run) try testing.expect(bench.model.channels[other].enabled);
    const settled = bench.model.write_back.?[channel];
    try bench.controller.start(channel, transfer(4, null));
    if (others_run) try bench.expect_copy(other);
    try testing.expectEqual(settled, bench.model.write_back.?[channel]);
    try testing.expectEqual(0, bench.model.stale_starts);
    try bench.expect_copy(channel);
    return inside;
}

test "a stop that meets the fetch of the descriptor ends, with or without a channel beside it" {
    for ([_]Stopper{ .stop, .stop_twice_after_a_hang }) |how| {
        for ([_]bool{ false, true }) |others_run| {
            for (1..9) |beats_left| {
                var held: usize = 0;
                var after: usize = 0;
                while (try run_with_fetch(@intCast(beats_left), how, others_run, after, &held)) after += 1;
                try testing.expect(held > 0);
            }
        }
    }
}

test "a stop that meets the fetch leaves the others alone when they are served during it" {
    var bench: Bench = .{};
    bench.init();
    const channel = try bench.claim();
    const other = try bench.claim();
    for (0..40) |gap| {
        for ([_]Model.Event{ .{ .beat = other }, .{ .complete = other } }) |event| {
            var results: Results = .{};
            try bench.controller.start(channel, transfer(8, null));
            try bench.controller.start(other, transfer(5, results.callback()));
            // The third access disables the channel.
            bench.model.schedule(2, .{ .fetch = .{ .channel = channel, .beats_left = 3 } });
            bench.model.then = .{ .gap = gap, .event = event };
            try bench.controller.stop(channel);
            try testing.expectEqual(null, bench.model.held);
            while (bench.model.event_at != null) bench.model.access();
            if (event == .beat) bench.model.end(other, .complete);
            bench.model.service();
            try testing.expectEqual(Results{ .done = 1 }, results);
            try testing.expect(!bench.model.lost[other]);
        }
    }
}

test "a stop that meets the fetch and a bus error on another channel at the same time" {
    // The error comes before or after the fetch, and somebody has seen it before the stop or not.
    for ([_]bool{ false, true }) |seen| {
        for (0..40) |gap| {
            var bench: Bench = .{};
            bench.init();
            const channel = try bench.claim();
            const failing = try bench.claim();
            const bystander = try bench.claim();
            var results: Results = .{};
            var others: Results = .{};
            try bench.controller.start(channel, transfer(8, null));
            try bench.controller.start(failing, transfer(5, results.callback()));
            try bench.controller.start(bystander, transfer(5, others.callback()));
            if (seen) {
                bench.model.never = .channel_complete;
                bench.model.end(failing, .bus_error);
                bench.model.service();
                try testing.expectEqual(.stuck, bench.controller.phases[failing]);
                bench.model.never = null;
                bench.model.schedule(2, .{ .fetch = .{ .channel = channel, .beats_left = 3 } });
            } else {
                bench.model.schedule(2, .{ .fetch = .{ .channel = channel, .beats_left = 3 } });
                bench.model.then = .{ .gap = gap, .event = .{ .bus_error = failing } };
            }
            try bench.controller.stop(channel);
            while (bench.model.event_at != null) bench.model.access();
            try testing.expectEqual(Results{ .bus_errors = 1 }, results);
            bench.model.end(bystander, .complete);
            bench.model.service();
            if (bench.model.lost[bystander]) try testing.expectEqual(Results{ .bus_errors = 1 }, others);
            if (seen) try bench.controller.stop(failing);
            for ([_]u4{ channel, failing, bystander }) |next| {
                try bench.controller.start(next, transfer(4, null));
                try bench.expect_copy(next);
            }
            try testing.expectEqual(0, bench.model.stale_starts);
        }
    }
}

test "a descriptor that stays after a bus error on another channel is written back before the stop ends" {
    var bench: Bench = .{};
    bench.init();
    const failing = try bench.claim();
    const channel = try bench.claim();
    try bench.controller.start(failing, transfer(5, null));
    try bench.controller.start(channel, transfer(5, null));
    bench.model.never = .channel_complete;
    bench.model.end(failing, .bus_error);
    try testing.expectEqual(.bus_error, bench.controller.poll(failing));
    bench.model.schedule(2, .{ .fetch = .{ .channel = channel, .beats_left = 3 } });
    try testing.expectError(error.Timeout, bench.controller.stop(channel));
    try testing.expect(bench.model.held != null);
    bench.model.never = null;
    try bench.controller.stop(channel);
    try testing.expectEqual(null, bench.model.held);
}

fn stream(half_length: usize, halves: *Halves) dmac.Stream {
    return .{
        .buffer = 0x2000_1000,
        .half_length = half_length,
        .register = 0x4200_4808,
        .direction = .from_memory,
        .beat = .half_word,
        .trigger = @fromBackingInt(0x28),
        .on_half = .{ .function = Halves.on_half, .context = halves },
    };
}

/// Hears a ring since its start. The halves must come in turn and complete, and say truly whether they began
/// after a pause.
const Halves = struct {
    controller: *Controller,
    ring: u1 = 0,
    calls: usize = 0,
    ends: usize = 0,
    pauses: usize = 0,
    bus_errors: usize = 0,
    last: ?u1 = null,
    /// Runs once, in the call after so many ends.
    hook: ?struct { ends: usize, function: *const fn (*Model) void } = null,

    fn on_half(context: ?*anyopaque, half: dmac.Half) void {
        const halves: *Halves = @ptrCast(@alignCast(context.?));
        const model = halves.controller.io;
        std.debug.assert(!model.masked and model.in_handler);
        halves.calls += 1;
        switch (half) {
            .bus_error => halves.bus_errors += 1,
            .ended => |ended| {
                const channel = @as(u4, halves.ring) * 2 + ended.half;
                std.debug.assert(!model.lost[channel] and model.stray_beats == 0);
                // The half belongs to its owner now, and its end is over.
                std.debug.assert(!model.channels[channel].enabled and !model.channels[channel].flags.complete);
                // Half 0 ends first.
                std.debug.assert(ended.half == halves.ends % 2);
                std.debug.assert(ended.paused == (model.software_started[channel] and halves.ends != 0));
                halves.ends += 1;
                if (ended.paused) halves.pauses += 1;
                halves.last = ended.half;
                if (halves.hook) |hook| if (hook.ends == halves.ends) {
                    halves.hook = null;
                    hook.function(model);
                };
            },
        }
    }
};

test "an enabled channel is seen until its transfer has ended or it has stopped" {
    var bench: Bench = .{};
    bench.init();
    // Without a claim the bus gate may be closed, so there is only the critical section.
    try testing.expect(!bench.controller.has_enabled_channel());
    try testing.expectEqual(1, bench.model.accesses);
    for (0..claimable) |_| {
        const channel = try bench.claim();
        try testing.expect(!bench.controller.has_enabled_channel());
        try bench.controller.start(channel, transfer(5, null));
        try testing.expect(bench.controller.has_enabled_channel());
        try testing.expect(!bench.model.masked);
        // It has disabled itself, and its owner has not looked yet.
        bench.model.end(channel, .complete);
        try testing.expect(!bench.controller.has_enabled_channel());
        try testing.expectEqual(.done, bench.controller.poll(channel));
    }
    try bench.controller.start(5, transfer(5, null));
    bench.model.never = .channel_disabled;
    try testing.expectError(error.Timeout, bench.controller.stop(5));
    try testing.expect(bench.controller.has_enabled_channel());
    bench.model.never = null;
    try bench.controller.stop(5);
    try testing.expect(!bench.controller.has_enabled_channel());
}

test "a ring is enabled from its start to its stop, whatever its halves do" {
    for (0..2) |number| {
        var bench: Bench = .{};
        bench.init();
        for (0..number) |_| _ = try bench.controller.claim_ring();
        const ring = try bench.controller.claim_ring();
        try testing.expect(!bench.controller.has_enabled_channel());
        var halves: Halves = .{ .controller = &bench.controller, .ring = ring };
        try bench.controller.start_ring(ring, stream(5, &halves));
        for (0..4) |_| {
            try testing.expect(bench.controller.has_enabled_channel());
            try bench.run_halves(&halves, 1);
        }
        try bench.controller.stop_ring(ring);
        try testing.expect(!bench.controller.has_enabled_channel());
    }
}

test "claims of rings and of channels do not mix" {
    var bench: Bench = .{};
    bench.init();
    try testing.expectEqual(0, try bench.controller.claim_ring());
    for (0..claimable) |_| _ = try bench.claim();
    try testing.expectError(error.NoChannel, bench.claim());
    try testing.expectEqual(1, try bench.controller.claim_ring());
    try testing.expectError(error.NoChannel, bench.controller.claim_ring());
    bench.controller.release_ring(0);
    try testing.expectError(error.NoChannel, bench.claim());
    try testing.expectEqual(0, try bench.controller.claim_ring());
    // Another claim leaves the clocks alone.
    try testing.expectEqual(4, bench.model.event_clock_connections);
}

test "an event clock that is taken gives no ring, and the next claim tries again" {
    for (0..4) |i| {
        var bench: Bench = .{};
        bench.init();
        const taken: u4 = events.starts(@intCast(i));
        bench.model.taken_event_clock = taken;
        for (0..i / 2) |_| _ = try bench.controller.claim_ring();
        for (0..2) |_| try testing.expectError(error.ChannelInUse, bench.controller.claim_ring());
        try bench.expect_phase(@intCast(i / 2), .free);
        bench.model.taken_event_clock = null;
        const ring = try bench.controller.claim_ring();
        try testing.expectEqual(i / 2, ring);
        var halves: Halves = .{ .controller = &bench.controller, .ring = ring };
        try bench.controller.start_ring(ring, stream(5, &halves));
        try bench.run_halves(&halves, 3);
    }
}

test "the descriptors, channels and event routes of a ring in each direction" {
    for ([_]bool{ false, true }) |to_memory| {
        for (0..2) |number| {
            var bench: Bench = .{};
            bench.init();
            for (0..number) |_| _ = try bench.controller.claim_ring();
            const ring = try bench.controller.claim_ring();
            var halves: Halves = .{ .controller = &bench.controller, .ring = ring };
            var settings = stream(100, &halves);
            if (to_memory) settings.direction = .to_memory;
            try testing.expectError(error.InvalidLength, bench.controller.start_ring(ring, stream(0, &halves)));
            try testing.expectError(error.InvalidLength, bench.controller.start_ring(ring, stream(65536, &halves)));
            try bench.controller.start_ring(ring, settings);
            for (0..2) |half| {
                const channel = 2 * number + half;
                const descriptor = bench.model.descriptors.?[channel];
                const memory: u32 = @intCast(0x2000_1000 + 200 * (half + 1));
                try testing.expect(descriptor.control.valid and descriptor.control.block_action == 1);
                try testing.expectEqual(1, descriptor.control.event_output);
                try testing.expectEqual(100, descriptor.count);
                try testing.expectEqual(!to_memory, descriptor.control.source_increment);
                try testing.expectEqual(to_memory, descriptor.control.destination_increment);
                try testing.expectEqual(if (to_memory) 0x4200_4808 else memory, descriptor.source);
                try testing.expectEqual(if (to_memory) memory else 0x4200_4808, descriptor.destination);
                try testing.expectEqual(0, descriptor.next);

                const state = bench.model.channels[channel];
                try testing.expect(state.enabled and state.interrupts and state.in_ring);
                try testing.expectEqual(half == 1, state.waits);
                try testing.expectEqual(dmac.Priority.level2, state.priority);
                try testing.expectEqual(0x28, @backingInt(state.trigger));

                // Channels 1 to 4 of the event system, and the end of the other half's block.
                try testing.expectEqual(channel + 2, bench.model.event_users[channel]);
                try testing.expectEqual(0x1e + 2 * number + 1 - half, bench.model.event_channels[channel + 1].generator);
            }
            try bench.run_halves(&halves, 3);
        }
    }
}

test "a ring reports its halves in turn, and starts again with the first one" {
    var bench: Bench = .{};
    bench.init();
    const ring = try bench.controller.claim_ring();
    for (0..4) |ends| {
        var halves: Halves = .{ .controller = &bench.controller };
        try bench.controller.start_ring(ring, stream(5, &halves));
        try bench.run_halves(&halves, ends);
        try testing.expectEqual(0, halves.pauses);
        try bench.controller.stop_ring(ring);
        try bench.expect_off(ring);
        bench.model.service();
        try testing.expectEqual(ends, halves.calls);
        try bench.controller.stop_ring(ring);
    }
    bench.controller.release_ring(ring);
}

test "both halves ended before the handler: the ring goes on after a pause" {
    for ([_]bool{ false, true }) |keeps_events| {
        for (0..3) |ends_before| {
            var bench: Bench = .{ .model = .{ .keeps_events = keeps_events } };
            bench.init();
            const ring = try bench.controller.claim_ring();
            var halves: Halves = .{ .controller = &bench.controller };
            try bench.controller.start_ring(ring, stream(5, &halves));
            try bench.run_halves(&halves, ends_before);
            const cs = bench.model.enter_critical_section();
            // The third one finds nothing that runs.
            for (0..3) |_| bench.model.end_half(ring, .complete);
            try testing.expectEqual(ends_before, halves.ends);
            cs.leave();
            try testing.expectEqual(ends_before + 2, halves.ends);
            try testing.expectEqual(0, halves.pauses);
            try bench.run_halves(&halves, 1);
            try testing.expectEqual(1, halves.pauses);
            try bench.run_halves(&halves, 3);
            try testing.expectEqual(1, halves.pauses);
        }
    }
}

/// A ring's half has ended. The first event comes before one of the accesses of the handler, and the second
/// one some accesses later. Returns whether each of them fell into the handler.
fn handler_with_events(keeps_events: bool, first: Model.Event, after: usize, second: ?Model.Event, gap: usize) !struct { bool, bool } {
    var bench: Bench = .{ .model = .{ .keeps_events = keeps_events } };
    bench.init();
    const ring = try bench.controller.claim_ring();
    var halves: Halves = .{ .controller = &bench.controller };
    try bench.controller.start_ring(ring, stream(5, &halves));
    try bench.run_halves(&halves, after % 2);
    bench.model.end_half(ring, .complete);
    bench.model.schedule(after, first);
    if (second) |event| bench.model.then = .{ .gap = gap, .event = event };
    bench.model.service();
    const inside = .{ bench.model.event_at == null or (second != null and bench.model.then == null), bench.model.event_at == null };
    bench.model.event_at = null;
    bench.model.then = null;

    try testing.expect(!bench.model.line());
    const failed = bench.model.half_errors[ring] != 0;
    try testing.expectEqual(@intFromBool(failed), halves.bus_errors);
    if (failed) {
        try testing.expect(halves.ends <= bench.model.ended_halves[ring]);
        try bench.expect_off(ring);
        halves = .{ .controller = &bench.controller };
        try bench.controller.start_ring(ring, stream(5, &halves));
    } else {
        try testing.expect(halves.ends <= bench.model.ended_halves[ring]);
    }
    const unheard = bench.model.ended_halves[ring] - halves.ends;
    // The ring is still in step.
    try bench.run_halves(&halves, 3);
    // Only a half that the ring began before the handler looked, and that it repeats after the pause.
    if (!failed) try testing.expect(unheard <= halves.pauses);
    return inside;
}

test "ends and errors between any two accesses of the handler" {
    var pairs: usize = 0;
    for ([_]bool{ false, true }) |keeps_events| {
        for ([_]Model.Event{ .{ .half = 0 }, .{ .two_halves = 0 }, .{ .half_error = 0 } }) |first| {
            var after: usize = 0;
            while ((try handler_with_events(keeps_events, first, after, null, 0))[0]) after += 1;
            try testing.expect(after >= 10);
            for ([_]Model.Event{ .{ .half = 0 }, .{ .half_error = 0 } }) |second| {
                for (0..after) |i| {
                    var gap: usize = 0;
                    while ((try handler_with_events(keeps_events, first, i, second, gap))[1]) gap += 1;
                    pairs += gap;
                }
            }
        }
    }
    try testing.expect(pairs > 1_000);
}

test "a half that ends during the callback pauses the ring" {
    const static = struct {
        fn end(model: *Model) void {
            model.end_half(0, .complete);
        }
    };
    for ([_]bool{ false, true }) |keeps_events| {
        // In the call for one half the other one ends. In the call for that one, nothing runs.
        for (1..3) |ends| {
            var bench: Bench = .{ .model = .{ .keeps_events = keeps_events } };
            bench.init();
            const ring = try bench.controller.claim_ring();
            var halves: Halves = .{ .controller = &bench.controller, .hook = .{ .ends = ends, .function = static.end } };
            try bench.controller.start_ring(ring, stream(5, &halves));
            for (0..ends) |_| {
                bench.model.end_half(ring, .complete);
                bench.model.service();
            }
            try testing.expectEqual(ends + 1, halves.ends);
            try bench.run_halves(&halves, 3);
            try testing.expectEqual(1, halves.pauses);
        }
    }
}

test "a ring whose halves end at once leaves the handler after its limit" {
    var bench: Bench = .{ .model = .{ .instant_halves = 4 * dmac.results_per_interrupt } };
    bench.init();
    const ring = try bench.controller.claim_ring();
    var halves: Halves = .{ .controller = &bench.controller };
    try bench.controller.start_ring(ring, stream(5, &halves));
    try testing.expectEqual(4 * dmac.results_per_interrupt, halves.ends);
    // Each pass of the handler takes both halves.
    try testing.expectEqual(2, bench.model.handler_entries);
    try bench.run_halves(&halves, 3);
}

const Bystanders = struct {
    var failing: u4 = undefined;
    var other: u4 = undefined;
    var results: Results = undefined;

    fn poll(model: *Model, channel: u4) void {
        if (model.controller.poll(channel)) |result| results.add(result);
    }

    /// The transfer of another channel is lost, so the recovery finds that a ring's could have been, too.
    fn recover(model: *Model) void {
        model.end(failing, .bus_error);
        model.end(other, .complete);
        poll(model, failing);
        poll(model, other);
    }

    fn fail(model: *Model) void {
        model.end(failing, .bus_error);
    }
};

test "a bus error on another channel while the ring pauses costs it a beat only if the error stays" {
    for ([_]bool{ false, true }) |recovers| {
        var bench: Bench = .{};
        bench.init();
        const ring = try bench.controller.claim_ring();
        Bystanders.failing = try bench.claim();
        Bystanders.other = try bench.claim();
        Bystanders.results = .{};
        // Nothing of the ring runs in the call for the second half.
        var halves: Halves = .{
            .controller = &bench.controller,
            .hook = .{ .ends = 2, .function = if (recovers) Bystanders.recover else Bystanders.fail },
        };
        try bench.controller.start_ring(ring, stream(5, &halves));
        try bench.controller.start(Bystanders.failing, transfer(5, null));
        try bench.controller.start(Bystanders.other, transfer(5, null));
        const cs = bench.model.enter_critical_section();
        for (0..2) |_| bench.model.end_half(ring, .complete);
        cs.leave();
        try testing.expectEqual(2, halves.ends);
        if (recovers) {
            try testing.expectEqual(Results{ .bus_errors = 2 }, Bystanders.results);
            try bench.run_halves(&halves, 3);
            try testing.expectEqual(1, halves.pauses);
        } else {
            bench.model.end_half(ring, .complete);
            bench.model.service();
            try testing.expectEqual(1, bench.model.lost_beats[ring]);
            try testing.expectEqual(2, halves.ends);
            try testing.expectEqual(1, halves.bus_errors);
            try bench.expect_off(ring);
        }
    }
}

test "a half that ends out of turn stops the ring" {
    for (0..2) |ends| {
        var bench: Bench = .{};
        bench.init();
        const ring = try bench.controller.claim_ring();
        var halves: Halves = .{ .controller = &bench.controller };
        try bench.controller.start_ring(ring, stream(5, &halves));
        try bench.run_halves(&halves, ends);
        // The one that waits.
        bench.model.channels[1 - ends].flags.complete = true;
        bench.model.service();
        try testing.expectEqual(ends, halves.ends);
        try testing.expectEqual(1, halves.bus_errors);
        try bench.expect_off(ring);
        halves = .{ .controller = &bench.controller };
        try bench.controller.start_ring(ring, stream(5, &halves));
        try bench.run_halves(&halves, 3);
    }
}

test "events before, in and after the stop of a ring, and a start after it" {
    for ([_]bool{ false, true }) |keeps_events| {
        for ([_]Model.Event{ .{ .half = 0 }, .{ .half_error = 0 }, .{ .two_halves = 0 } }) |event| {
            // Halves that have ended before, the last of which the handler has not served.
            for (0..4) |ends| {
                var after: usize = 0;
                while (true) : (after += 1) {
                    var bench: Bench = .{ .model = .{ .keeps_events = keeps_events } };
                    bench.init();
                    const ring = try bench.controller.claim_ring();
                    var halves: Halves = .{ .controller = &bench.controller };
                    try bench.controller.start_ring(ring, stream(5, &halves));
                    try bench.run_halves(&halves, ends -| 1);
                    bench.model.line_enabled = ends == 0;
                    if (ends != 0) bench.model.end_half(ring, .complete);
                    const calls = halves.calls;
                    bench.model.schedule(after, event);
                    try bench.controller.stop_ring(ring);
                    if (bench.model.event_at != null) break;
                    try testing.expect(halves.calls <= calls + 2);
                    bench.model.line_enabled = true;
                    const heard = halves.calls;
                    bench.model.service();
                    try testing.expectEqual(heard, halves.calls);
                    try bench.expect_off(ring);

                    halves = .{ .controller = &bench.controller };
                    try bench.controller.start_ring(ring, stream(5, &halves));
                    try bench.run_halves(&halves, 3);
                    try testing.expectEqual(0, halves.pauses);
                }
                try testing.expect(after > 0);
            }
        }
    }
}

test "a half that ends between any two accesses of a start" {
    for ([_]bool{ false, true }) |keeps_events| {
        // Of this ring and of the other one.
        for (0..2) |ending| {
            var after: usize = 0;
            while (true) : (after += 1) {
                var bench: Bench = .{ .model = .{ .keeps_events = keeps_events } };
                bench.init();
                var halves: [2]Halves = .{ .{ .controller = &bench.controller }, .{ .controller = &bench.controller, .ring = 1 } };
                for (0..2) |_| _ = try bench.controller.claim_ring();
                try bench.controller.start_ring(1, stream(5, &halves[1]));
                bench.model.schedule(after, .{ .half = @intCast(ending) });
                try bench.controller.start_ring(0, stream(5, &halves[0]));
                if (bench.model.event_at != null) break;
                for (&halves, bench.model.ended_halves) |*ring, ended| {
                    try testing.expectEqual(ended, ring.ends);
                    try bench.run_halves(ring, 3);
                    try testing.expectEqual(0, ring.pauses);
                }
            }
            try testing.expect(after > 0);
        }
    }
}

test "an error in either half ends the ring once, also with the end of a half" {
    for (0..2) |ends| {
        for ([_]bool{ false, true }) |with_end| {
            var bench: Bench = .{};
            bench.init();
            const ring = try bench.controller.claim_ring();
            var halves: Halves = .{ .controller = &bench.controller };
            try bench.controller.start_ring(ring, stream(5, &halves));
            try bench.run_halves(&halves, ends);
            if (with_end) bench.model.end_half(ring, .complete);
            bench.model.end_half(ring, .bus_error);
            bench.model.service();
            try testing.expect(halves.ends == ends or (with_end and halves.ends == ends + 1));
            try testing.expectEqual(1, halves.bus_errors);
            try bench.expect_off(ring);
            const calls = halves.calls;
            bench.model.service();
            try testing.expectEqual(calls, halves.calls);

            halves = .{ .controller = &bench.controller };
            try bench.controller.start_ring(ring, stream(5, &halves));
            try bench.run_halves(&halves, 3);
        }
    }
}

test "a wait of the handler that does not end leaves the ring stuck until a stop succeeds" {
    for ([_]dmac.Wait{ .channel_disabled, .channel_written_back, .channel_reset, .channel_complete }) |event| {
        // One half has ended, both have, or one has an error.
        for (0..3) |pending| {
            var stuck: usize = 0;
            for (0..60) |after| {
                var bench: Bench = .{};
                bench.init();
                const ring = try bench.controller.claim_ring();
                var halves: Halves = .{ .controller = &bench.controller };
                try bench.controller.start_ring(ring, stream(5, &halves));
                const cs = bench.model.enter_critical_section();
                for (0..if (pending == 0) 1 else 2) |i| bench.model.end_half(ring, if (pending == 2 and i == 1) .bus_error else .complete);
                bench.model.schedule(after, .{ .never = event });
                cs.leave();
                bench.model.event_at = null;
                try testing.expect(halves.bus_errors <= 1);
                try testing.expect(!bench.model.line());
                if (bench.controller.phases[0] == .stuck) {
                    stuck += 1;
                    try testing.expectEqual(1, halves.bus_errors);
                    try bench.expect_phase(ring, .stuck);
                    const calls = halves.calls;
                    try testing.expectError(error.Timeout, bench.controller.start_ring(ring, stream(5, &halves)));
                    // A block that still runs is stopped by now, or its end is dropped.
                    bench.model.end_half(ring, .complete);
                    bench.model.service();
                    try testing.expect(!bench.model.line());
                    bench.model.never = null;
                    try testing.expectError(error.Timeout, bench.controller.start_ring(ring, stream(5, &halves)));
                    try bench.controller.stop_ring(ring);
                    try testing.expectEqual(calls, halves.calls);
                } else if (pending == 2) {
                    try testing.expectEqual(1, halves.bus_errors);
                } else {
                    try testing.expectEqual(0, halves.bus_errors);
                    try testing.expectEqual(pending + 1, halves.ends);
                    bench.model.never = null;
                    try bench.controller.stop_ring(ring);
                }
                bench.model.never = null;
                try bench.expect_off(ring);
                halves = .{ .controller = &bench.controller };
                try bench.controller.start_ring(ring, stream(5, &halves));
                try bench.run_halves(&halves, 3);
            }
            const meets_the_wait = switch (event) {
                .channel_disabled, .channel_reset => true,
                .channel_written_back => pending != 0,
                .channel_complete => pending == 2,
                else => unreachable,
            };
            try testing.expectEqual(meets_the_wait, stuck > 0);
        }
    }
}

test "the stop of a ring tries the other channel if one does not stop" {
    for ([_]dmac.Wait{ .channel_disabled, .channel_reset }) |event| {
        for (0..2) |refusing| {
            for (0..2) |ends| {
                var bench: Bench = .{};
                bench.init();
                const ring = try bench.controller.claim_ring();
                var halves: Halves = .{ .controller = &bench.controller };
                try bench.controller.start_ring(ring, stream(5, &halves));
                try bench.run_halves(&halves, ends);
                bench.model.never = event;
                bench.model.never_channel = @intCast(refusing);
                for (0..2) |_| {
                    try testing.expectError(error.Timeout, bench.controller.stop_ring(ring));
                    try testing.expect(!bench.model.channels[1 - refusing].enabled);
                    try testing.expect(!bench.model.channels[1 - refusing].in_ring);
                    try bench.expect_phase(ring, .stuck);
                }
                bench.model.never = null;
                try bench.controller.stop_ring(ring);
                try bench.expect_off(ring);
                halves = .{ .controller = &bench.controller };
                try bench.controller.start_ring(ring, stream(5, &halves));
                try bench.run_halves(&halves, 3);
            }
        }
    }
}

test "both rings start and stop in each order beside channels" {
    for (0..2) |first| {
        var bench: Bench = .{};
        bench.init();
        var halves: [2]Halves = .{ .{ .controller = &bench.controller }, .{ .controller = &bench.controller, .ring = 1 } };
        for (0..2) |_| _ = try bench.controller.claim_ring();
        for ([_]usize{ first, 1 - first }) |ring| {
            try bench.controller.start_ring(@intCast(ring), stream(5, &halves[ring]));
            try bench.run_halves(&halves[ring], ring + 1);
        }
        // The lowest channel.
        var channel = try bench.claim();
        while (bench.claim()) |lower| channel = lower else |_| {}
        try testing.expectEqual(rules.own_channel + 1, channel);
        var results: Results = .{};
        for (0..10) |i| {
            try bench.controller.start(channel, transfer(5, results.callback()));
            const cs = bench.model.enter_critical_section();
            bench.model.end_half(0, .complete);
            bench.model.end(channel, .complete);
            bench.model.end_half(1, .complete);
            cs.leave();
            try bench.controller.start(channel, transfer(5, results.callback()));
            bench.model.end_half(@intCast(i % 2), .complete);
            try bench.controller.stop(channel);
        }
        try testing.expectEqual(Results{ .done = 10 }, results);
        for (&halves, 0..) |*ring, number| {
            try testing.expectEqual(number + 1 + 15, ring.ends);
            try testing.expectEqual(0, ring.pauses + ring.bus_errors);
        }
        for ([_]usize{ first, 1 - first }) |stopped| {
            try bench.controller.stop_ring(@intCast(stopped));
            try bench.expect_off(@intCast(stopped));
            if (stopped == first) try bench.run_halves(&halves[1 - first], 3);
        }
    }
}

/// The DMAC reads the descriptor of the moving channel before one of the accesses of the ring's stop. Returns false
/// when the stop was over before that.
fn stop_ring_with_fetch(ends: usize, beats_left: u16, hangs: bool, after: usize, held: *usize) !bool {
    var bench: Bench = .{};
    bench.init();
    const ring = try bench.controller.claim_ring();
    var halves: Halves = .{ .controller = &bench.controller };
    try bench.controller.start_ring(ring, stream(8, &halves));
    try bench.run_halves(&halves, ends);
    const moving: u4 = @intCast(ends % 2);
    bench.model.schedule(after, .{ .fetch = .{ .channel = moving, .beats_left = beats_left } });
    if (hangs) {
        bench.model.never = .channel_complete;
        const before = bench.model.accesses;
        bench.controller.stop_ring(ring) catch |err| {
            try testing.expectEqual(error.Timeout, err);
            try testing.expect(bench.model.accesses - before < 1_100);
            try bench.expect_phase(ring, .stuck);
            for (bench.model.channels[0..2]) |channel| try testing.expect(!channel.enabled);
        };
        bench.model.never = null;
    }
    const written = bench.model.write_back.?[moving];
    try bench.controller.stop_ring(ring);
    const inside = bench.model.event_at == null;
    bench.model.event_at = null;
    if (!std.meta.eql(written, bench.model.write_back.?[moving])) held.* += 1;
    try testing.expectEqual(null, bench.model.held);
    try bench.expect_off(ring);
    try testing.expectEqual(ends, halves.calls);

    const channel = try bench.claim();
    const settled = bench.model.write_back.?[0..2].*;
    halves = .{ .controller = &bench.controller };
    try bench.controller.start_ring(ring, stream(5, &halves));
    try bench.controller.start(channel, transfer(4, null));
    try bench.expect_copy(channel);
    try testing.expectEqual(settled, bench.model.write_back.?[0..2].*);
    try testing.expectEqual(0, bench.model.stale_starts);
    try bench.run_halves(&halves, 3);
    return inside;
}

test "the stop of a ring that meets the fetch of the descriptor ends, in each half and at each beat" {
    for ([_]bool{ false, true }) |hangs| {
        for (0..2) |ends| {
            for (1..9) |beats_left| {
                var held: usize = 0;
                var after: usize = 0;
                while (try stop_ring_with_fetch(ends, @intCast(beats_left), hangs, after, &held)) after += 1;
                try testing.expect(held > 0);
            }
        }
    }
}

test "a ring that pauses stops the channel that has just begun, also in the fetch of its descriptor" {
    for ([_]bool{ false, true }) |with_error| {
        var held: usize = 0;
        for (0..60) |after| {
            for (0..20) |gap| {
                var bench: Bench = .{};
                bench.init();
                const failing = try bench.claim();
                const ring = try bench.controller.claim_ring();
                var halves: Halves = .{ .controller = &bench.controller };
                try bench.controller.start_ring(ring, stream(5, &halves));
                try bench.controller.start(failing, transfer(5, null));
                const cs = bench.model.enter_critical_section();
                bench.model.end_half(ring, .complete);
                // The other half ends while the handler arms this one, and its event starts it.
                bench.model.schedule(after, .{ .half = ring });
                bench.model.then = .{ .gap = gap, .event = .{ .fetch = .{ .channel = 0, .beats_left = 3 } } };
                if (with_error) bench.model.end(failing, .bus_error);
                cs.leave();
                while (bench.model.event_at != null) bench.model.access();
                bench.model.service();
                try testing.expectEqual(0, bench.model.stale_starts);
                if (bench.model.write_back.?[0].count == 3) held += 1;
                try testing.expectEqual(@intFromBool(with_error), halves.bus_errors);
                if (!with_error) try bench.run_halves(&halves, 3);
                try bench.controller.stop_ring(ring);
                try bench.controller.stop(failing);
                try testing.expectEqual(null, bench.model.held);
                halves = .{ .controller = &bench.controller };
                try bench.controller.start_ring(ring, stream(5, &halves));
                try bench.run_halves(&halves, 3);
            }
        }
        if (!with_error) try testing.expect(held > 0);
    }
}
