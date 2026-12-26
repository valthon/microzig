//! Runs the channel state machine of dmac.zig on a model of the DMAC.
const std = @import("std");
const dmac = @import("dmac.zig");
const rules = @import("dmac_rules.zig");
const testing = std.testing;

const count = rules.channel_count;

/// Applies `CHID` selection, enable protection and flag clearing. Every method is one register
/// access. The scheduled event runs before the access with its number, whatever the interrupt
/// mask is; an interrupt waits until interrupts are on.
const Model = struct {
    const Channel = struct {
        enabled: bool = false,
        interrupts: bool = false,
        flags: dmac.Flags = .{ .transfer_error = false, .complete = false },
        priority: dmac.Priority = .level0,
        trigger: dmac.Trigger = .software,
    };
    const Event = union(enum) {
        complete: u4,
        bus_error: u4,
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
    selected: u4 = 0,
    channels: [count]Channel = @splat(.{}),
    active: ?u4 = null,
    in_channel_reset: bool = false,
    /// Not in the data sheet: after a bus error the DMAC names the failed channel as active, also after its reset.
    /// The next transfer that it serves, on any channel, completes without a copy and ends this state.
    loses_next: bool = false,
    /// The channel's last transfer completed without a copy.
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

    fn access(model: *Model) void {
        if (model.event_at == model.accesses) {
            const event = model.event;
            if (model.then) |then| {
                model.schedule(1 + then.gap, then.event);
                model.then = null;
            } else model.event_at = null;
            switch (event) {
                .complete => |channel| model.end(channel, .complete),
                .bus_error => |channel| model.end(channel, .bus_error),
                .isr => |isr| model.waiting_isr = isr,
            }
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

    fn schedule(model: *Model, after: usize, event: Event) void {
        model.event_at = model.accesses + after;
        model.event = event;
    }

    /// The end of a block, unless the channel stopped first.
    fn end(model: *Model, channel: u4, how: enum { complete, bus_error }) void {
        const state = &model.channels[channel];
        if (!state.enabled) return;
        state.enabled = false;
        switch (how) {
            .complete => {
                state.flags.complete = true;
                model.lost[channel] = model.loses_next;
                if (model.loses_next) model.active = null;
                model.loses_next = false;
            },
            .bus_error => {
                state.flags.transfer_error = true;
                model.active = channel;
                model.loses_next = true;
            },
        }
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
        if (model.never == event) return false;
        switch (event) {
            .controller_disabled => return !model.controller_enabled,
            .controller_reset => model.in_controller_reset = false,
            .channel_disabled => return !model.channels[model.selected].enabled,
            .channel_written_back => return model.active != channel,
            .channel_reset => model.in_channel_reset = false,
            .channel_complete => return model.channels[model.selected].flags.complete,
        }
        return true;
    }

    pub fn select_channel(model: *Model, channel: u4) void {
        model.access();
        model.selected = channel;
    }

    pub fn disable_channel(model: *Model) void {
        model.access();
        if (model.never != .channel_disabled) model.channels[model.selected].enabled = false;
    }

    pub fn reset_channel(model: *Model) void {
        model.access();
        std.debug.assert(model.active != model.selected or model.loses_next);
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

    pub fn enable_channel_interrupts(model: *Model) void {
        model.access();
        model.channels[model.selected].interrupts = true;
    }

    pub fn enable_channel(model: *Model) void {
        model.access();
        std.debug.assert(model.controller_enabled);
        const channel = &model.channels[model.selected];
        std.debug.assert(!channel.flags.complete and !channel.flags.transfer_error);
        std.debug.assert(model.descriptors.?[model.selected].control.valid);
        channel.enabled = true;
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
    for (0..count) |i| try testing.expectEqual(count - 1 - i, try bench.claim());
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
    while (bench.claim()) |_| {} else |_| {}
    bench.controller.interrupt();
    // Channel 0 is the one that INTPEND names without a pending interrupt.
    try bench.controller.start(0, transfer(4, null));
    bench.model.end(0, .complete);
    bench.controller.interrupt();
    try testing.expectEqual(.done, bench.controller.poll(0));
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

test "stop waits for its own descriptor also after a bus error on another channel" {
    var bench: Bench = .{};
    bench.init();
    const failing = try bench.claim();
    const channel = try bench.claim();
    try bench.controller.start(failing, transfer(5, null));
    try bench.controller.start(channel, transfer(5, null));
    bench.model.never = .channel_complete;
    bench.model.end(failing, .bus_error);
    try testing.expectEqual(.bus_error, bench.controller.poll(failing));
    bench.model.never = null;
    bench.model.loses_next = false;
    bench.model.active = channel;
    try testing.expectError(error.Timeout, bench.controller.stop(channel));
    bench.model.active = null;
    try bench.controller.stop(channel);
}

test "stop waits until the DMAC has written its descriptor back" {
    var bench: Bench = .{};
    bench.init();
    const channel = try bench.claim();
    try bench.controller.start(channel, transfer(5, null));
    // The model's reset asserts that the channel is not the active one.
    bench.model.active = channel;
    try testing.expectError(error.Timeout, bench.controller.stop(channel));
    bench.model.active = null;
    try bench.controller.stop(channel);
}
