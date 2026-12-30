//! Owner of the DMA controller's channels. See docs/design/samd21-dmac.md.
//! "DS" is DS40001882L.
const microzig = @import("microzig");
const clock_channels = @import("clock_channels.zig");
const events = @import("events.zig");
const rules = @import("dmac_rules.zig");

pub const Beat = rules.Beat;
pub const Address = rules.Address;

/// Arbitration levels, 3 first (DS 20.6.2.4). The design doc says which driver uses which.
pub const Priority = enum(u2) { level0, level1, level2, level3 };

/// Trigger sources, DS 20.8.19. Each trigger moves one beat.
pub const Trigger = enum(u6) {
    /// `Channel.trigger`.
    software = 0,
    _,

    pub fn sercom_receive(sercom: u3) Trigger {
        return @fromBackingInt(1 + 2 * @as(u6, sercom));
    }

    pub fn sercom_transmit(sercom: u3) Trigger {
        return @fromBackingInt(2 + 2 * @as(u6, sercom));
    }
};

pub const Result = enum {
    done,
    /// The bus refused an access, or something overwrote the descriptor. Also given when such an error on
    /// another channel can have cost this transfer its data.
    bus_error,
};

/// Runs with interrupts masked, in the DMAC handler or inside `Channel.poll`. The channel is idle
/// by then, so the function can start it again.
pub const Callback = struct {
    function: *const fn (context: ?*anyopaque, result: Result) void,
    context: ?*anyopaque,

    /// Drivers build callbacks here, because only an image with the handler gets the interrupt.
    pub fn init(function: *const fn (context: ?*anyopaque, result: Result) void, context: ?*anyopaque) Callback {
        if (comptime !handler_installed()) @compileError("a DMA callback" ++ needs_handler);
        return .{ .function = function, .context = context };
    }
};

/// The buffers belong to the DMAC from `Channel.start` until a result or `Channel.stop`. The DMAC
/// reaches SRAM and the registers of the peripherals on bridge C, such as the SERCOMs, timers and
/// converters, and it reads flash. An access to `PORT`, `PM` or `NVMCTRL` is a bus error.
pub const Transfer = struct {
    source: Address,
    destination: Address,
    beat: Beat,
    /// In beats, 1 to 65535.
    count: usize,
    trigger: Trigger,
    priority: Priority = .level0,
    on_done: ?Callback = null,
};

/// What `Stream.on_half` hears.
pub const Half = union(enum) {
    /// The halves end in turn, beginning with the first one, and each end is reported.
    ended: struct {
        half: u1,
        /// The stream stopped before this half, since the handler could not run in time. It has missed
        /// triggers.
        paused: bool,
    },
    /// The ring has stopped. `Ring.start` starts it again, or returns `Timeout` until a `Ring.stop` succeeds,
    /// if the DMAC did not answer in time. The bus refused an access, or something
    /// overwrote a descriptor, or such an error on another channel can have cost the ring a beat.
    bus_error,
};

/// Runs in the DMAC handler with interrupts enabled. It must not call the functions of a `Ring`.
pub const HalfCallback = struct {
    function: *const fn (context: ?*anyopaque, half: Half) void,
    context: ?*anyopaque,
};

/// An endless transfer between a peripheral register and two halves of a buffer in turn. The
/// buffer belongs to the DMAC until `Ring.stop` or a bus error, except the half that has just ended, until
/// `on_half` returns. Start the source of the triggers after the ring, and stop it after the ring.
pub const Stream = struct {
    /// Address of the first half. The second one follows it.
    buffer: usize,
    /// Beats in each half, 1 to 65535. A half must last longer than the longest time with interrupts
    /// masked, or the stream pauses.
    half_length: usize,
    register: usize,
    direction: enum { from_memory, to_memory },
    beat: Beat,
    trigger: Trigger,
    priority: Priority = .level2,
    on_half: HalfCallback,
};

pub const Ring = struct {
    number: u1,

    pub fn release(ring: Ring) void {
        controller.release_ring(ring.number);
    }

    /// After a `Timeout` only `stop` makes the ring usable again.
    pub fn start(ring: Ring, stream: Stream) error{ InvalidLength, Timeout }!void {
        try controller.start_ring(ring.number, stream);
    }

    /// Drops what `on_half` has not heard yet. After a `Timeout` the DMAC may still use the buffer.
    pub fn stop(ring: Ring) error{Timeout}!void {
        try controller.stop_ring(ring.number);
    }
};

/// A ring needs the interrupt handler.
pub fn claim_ring() ClaimRingError!Ring {
    if (comptime !handler_installed()) @compileError("a DMA ring" ++ needs_handler);
    return .{ .number = try controller.claim_ring() };
}

pub const Channel = struct {
    number: u4,

    pub fn release(channel: Channel) void {
        controller.release(channel.number);
    }

    /// Starts one block. After a `Timeout` only `stop` makes the channel usable again.
    pub fn start(channel: Channel, transfer: Transfer) error{ InvalidLength, Timeout }!void {
        try controller.start(channel.number, transfer);
    }

    /// Requests one beat of a `.software` transfer. The hardware keeps one request. A second one before
    /// that beat has started can be lost: the register has one bit for each channel, and a write of 0 clears
    /// it (DS 20.8.8). Any call of this driver can write it for another channel, and so can its handler.
    pub fn trigger(channel: Channel) void {
        controller.io.request_beat(channel.number);
    }

    /// Takes the result of the transfer that ended, once. `null` when it still runs, and when the
    /// interrupt handler was first.
    pub fn poll(channel: Channel) ?Result {
        return controller.poll(channel.number);
    }

    /// Ends a transfer early and drops its result. After a `Timeout` the DMAC may still use the buffers.
    pub fn stop(channel: Channel) error{Timeout}!void {
        try controller.stop(channel.number);
    }
};

pub fn claim() error{ NoChannel, Timeout }!Channel {
    return .{ .number = try controller.claim() };
}

/// Whether the DMAC has work on any channel: a transfer, a ring, or a channel that did not stop. A channel that is only
/// claimed has none.
pub fn has_enabled_channel() bool {
    return controller.has_enabled_channel();
}

/// Install it as `microzig_options.interrupts.DMAC`.
pub fn interrupt() callconv(.c) void {
    controller.interrupt();
}

/// The errors of `hal.clocks` are about the clocks of the ring's event channels.
pub const ClaimRingError = clock_channels.Error || error{NoChannel};

const needs_handler = " needs `.DMAC = .{ .c = hal.dmac.interrupt }` in microzig_options.interrupts";

fn handler_installed() bool {
    const handler = microzig.options.interrupts.DMAC orelse return false;
    return handler.c == &interrupt;
}

var controller: Controller(Registers) = .{ .io = .{} };

pub const Wait = enum { controller_disabled, controller_reset, channel_disabled, channel_written_back, channel_reset, channel_complete };

/// Far above the few bus cycles of a beat or a reset (DS 20.6.2.2, 20.6.3.6), and above one beat of
/// every other channel.
const wait_limit = 1_000;

/// A channel that restarts itself must not hold the CPU in one handler entry.
pub const results_per_interrupt = 24;

/// The channel state machine. `Io` makes the register accesses, one for each call, so that host
/// tests can run it on a model of the DMAC.
pub fn Controller(comptime Io: type) type {
    return struct {
        const Self = @This();

        io: Io,
        ready: bool = false,
        phases: [rules.channel_count]rules.Phase = @splat(.free),
        callbacks: [rules.channel_count]?Callback = @splat(null),
        /// The DMAC reads the first and writes the second. DS 20.8.15 and 20.8.16 ask for 8-byte
        /// alignment.
        descriptors: [rules.channel_count]rules.Descriptor align(16) = @splat(.invalid),
        write_back: [rules.channel_count]rules.Descriptor align(16) = @splat(.invalid),
        /// A bit for each channel that has started and has not been taken care of since, so only these can
        /// have an error flag.
        started: u16 = 0,
        /// The channel with the last bus error, while the DMAC may still lose the next transfer.
        failed: ?u4 = null,
        /// Transfers that ran while the DMAC lost one.
        suspect: [rules.channel_count]bool = @splat(false),
        /// Source and destination of the driver's own transfer.
        scratch: [2]u32 = @splat(0),
        rings: [rules.ring_count]RingState = @splat(.{}),

        const RingState = struct {
            event_clocks_connected: bool = false,
            priority: Priority = undefined,
            trigger: Trigger = undefined,
            on_half: HalfCallback = undefined,
            /// The half that ends next. The channel of the other one waits for its event, unless it has not been
            /// armed yet.
            next_ends: u1 = 0,
            /// The half that ends next began after a pause.
            paused: bool = false,
        };

        pub fn claim(self: *Self) error{ NoChannel, Timeout }!u4 {
            const cs = self.io.enter_critical_section();
            defer cs.leave();
            try self.set_up();
            const channel = rules.choose_channel(&self.phases) orelse return error.NoChannel;
            self.phases[channel] = .idle;
            return channel;
        }

        pub fn claim_ring(self: *Self) ClaimRingError!u1 {
            const cs = self.io.enter_critical_section();
            defer cs.leave();
            try self.set_up();
            const ring = rules.choose_ring(&self.phases) orelse return error.NoChannel;
            self.io.open_event_gate();
            const state = &self.rings[ring];
            if (!state.event_clocks_connected) {
                for (channels_of(ring)) |channel| try self.io.connect_event_clock(events.starts(channel));
                state.event_clocks_connected = true;
            }
            self.io.request_event_clocks();
            self.set_ring_phase(ring, .idle);
            return ring;
        }

        fn channels_of(ring: u1) [2]u2 {
            return .{ rules.ring_channel(ring, 0), rules.ring_channel(ring, 1) };
        }

        fn ring_phase(self: *const Self, ring: u1) rules.Phase {
            return self.phases[rules.ring_channel(ring, 0)];
        }

        fn set_ring_phase(self: *Self, ring: u1, phase: rules.Phase) void {
            for (channels_of(ring)) |channel| self.phases[channel] = phase;
        }

        fn set_up(self: *Self) error{Timeout}!void {
            if (self.ready) return;
            self.io.open_bus_gate();
            // DS 20.6.2.2. The reset is ignored while the controller is enabled.
            self.io.disable_controller();
            if (!self.wait(.controller_disabled, 0)) return error.Timeout;
            self.io.reset_controller();
            if (!self.wait(.controller_reset, 0)) return error.Timeout;
            self.io.set_sections(&self.descriptors, &self.write_back);
            self.io.set_quality_of_service();
            self.io.enable_controller();
            self.io.enable_interrupt_line();
            self.ready = true;
        }

        pub fn release(self: *Self, channel: u4) void {
            const cs = self.io.enter_critical_section();
            defer cs.leave();
            if (self.phases[channel] != .idle) @panic("released a DMA channel that is not idle");
            self.phases[channel] = .free;
        }

        pub fn release_ring(self: *Self, ring: u1) void {
            const cs = self.io.enter_critical_section();
            defer cs.leave();
            if (self.ring_phase(ring) != .idle) @panic("released a DMA ring that is not idle");
            self.set_ring_phase(ring, .free);
        }

        pub fn start(self: *Self, channel: u4, transfer: Transfer) error{ InvalidLength, Timeout }!void {
            const descriptor = try rules.encode(transfer.source, transfer.destination, transfer.beat, transfer.count);
            const cs = self.io.enter_critical_section();
            defer cs.leave();
            switch (self.phases[channel]) {
                .free => @panic("started a DMA channel without a claim"),
                .running => @panic("started a running DMA channel"),
                .stuck => return error.Timeout,
                .idle => {},
            }
            try self.halt(channel);
            // The driver's own transfer has selected another one.
            self.io.select_channel(channel);
            self.descriptors[channel] = descriptor;
            self.callbacks[channel] = transfer.on_done;
            self.suspect[channel] = false;
            self.started |= bit(channel);
            self.io.set_up_channel(transfer.priority, transfer.trigger);
            if (transfer.on_done != null) self.io.enable_channel_interrupts();
            self.phases[channel] = .running;
            // The buffer and the descriptor must be in memory before the DMAC reads them.
            self.io.barrier();
            self.io.enable_channel();
        }

        pub fn start_ring(self: *Self, ring: u1, stream: Stream) error{ InvalidLength, Timeout }!void {
            const half_size = stream.half_length *| stream.beat.bytes();
            const register: Address = .{ .fixed = stream.register };
            var descriptors: [2]rules.Descriptor = undefined;
            for (&descriptors, 0..) |*descriptor, half| {
                const memory: Address = .{ .increment = stream.buffer +| half * half_size };
                descriptor.* = switch (stream.direction) {
                    .from_memory => try rules.encode(memory, register, stream.beat, stream.half_length),
                    .to_memory => try rules.encode(register, memory, stream.beat, stream.half_length),
                };
                descriptor.control.event_output = 1;
            }
            const cs = self.io.enter_critical_section();
            defer cs.leave();
            switch (self.ring_phase(ring)) {
                .free => @panic("started a DMA ring without a claim"),
                .running => @panic("started a running DMA ring"),
                .stuck => return error.Timeout,
                .idle => {},
            }
            try self.halt_ring(ring);
            for (channels_of(ring), descriptors) |channel, descriptor| self.descriptors[channel] = descriptor;
            const state = &self.rings[ring];
            state.priority = stream.priority;
            state.trigger = stream.trigger;
            state.on_half = stream.on_half;
            state.paused = false;
            self.set_ring_phase(ring, .running);
            self.begin_ring(ring, 0);
        }

        /// Both channels are reset, so that nothing is left of an event that nobody took, and a channel that has
        /// moved a block waits for its event.
        fn begin_ring(self: *Self, ring: u1, first: u1) void {
            const state = &self.rings[ring];
            const channels = channels_of(ring);
            for (channels) |channel| {
                self.suspect[channel] = false;
                self.started |= bit(channel);
            }
            for (channels, 0..) |channel, half| {
                // DS 24.6.2.3 wants the user first.
                self.io.connect_event_user(events.user_of(channel), events.starts(channel));
                self.io.connect_event_generator(events.starts(channel), events.generator_of(channels[1 - half]));
            }
            for (channels) |channel| {
                self.io.select_channel(channel);
                self.arm_selected(state);
            }
            state.next_ends = first;
            self.io.send_event(events.starts(channels[first]));
        }

        /// The channel is reset. It waits for its event then.
        fn arm_selected(self: *Self, state: *const RingState) void {
            self.io.set_up_ring_channel(state.priority, state.trigger);
            self.io.enable_channel_interrupts();
            // The buffer and the descriptor must be in memory before the DMAC reads them.
            self.io.barrier();
            self.io.enable_channel();
        }

        pub fn poll(self: *Self, channel: u4) ?Result {
            const cs = self.io.enter_critical_section();
            defer cs.leave();
            switch (self.phases[channel]) {
                .free => @panic("polled a DMA channel without a claim"),
                .idle, .stuck => return null,
                .running => {},
            }
            self.io.select_channel(channel);
            const flags = self.io.channel_flags();
            if (!flags.any()) return null;
            return self.finish(channel, flags);
        }

        pub fn stop(self: *Self, channel: u4) error{Timeout}!void {
            const cs = self.io.enter_critical_section();
            defer cs.leave();
            switch (self.phases[channel]) {
                .free => @panic("stopped a DMA channel without a claim"),
                .idle => return,
                .running, .stuck => {},
            }
            try self.halt(channel);
        }

        pub fn stop_ring(self: *Self, ring: u1) error{Timeout}!void {
            const cs = self.io.enter_critical_section();
            defer cs.leave();
            switch (self.ring_phase(ring)) {
                .free => @panic("stopped a DMA ring without a claim"),
                .idle => return,
                .running, .stuck => {},
            }
            try self.halt_ring(ring);
        }

        pub fn has_enabled_channel(self: *Self) bool {
            const cs = self.io.enter_critical_section();
            defer cs.leave();
            // Startup has turned the controller off, and only `set_up` turns it on.
            if (!self.ready) return false;
            for (0..rules.channel_count) |channel| {
                self.io.select_channel(@intCast(channel));
                if (!self.io.reached(.channel_disabled, @intCast(channel))) return true;
            }
            return false;
        }

        pub fn interrupt(self: *Self) void {
            for (0..results_per_interrupt) |_| {
                switch (self.serve_channel()) {
                    .none => return,
                    .served => {},
                    .ring => |ended| self.serve_ring(ended.ring, ended.half),
                }
            }
        }

        const Served = union(enum) {
            none,
            served,
            ring: struct { ring: u1, half: Half },
        };

        fn serve_channel(self: *Self) Served {
            const cs = self.io.enter_critical_section();
            defer cs.leave();
            const channel, const flags = self.io.pending_interrupt();
            if (!flags.any()) return .none;
            if (self.phases[channel] != .running) {
                if (flags.transfer_error) self.note_failure(channel);
                self.io.clear_flags(channel, flags);
                return .served;
            }
            if (channel < rules.ring_channel_count) {
                const ring: u1 = @intCast(channel / 2);
                return .{ .ring = .{ .ring = ring, .half = self.end_half(ring) } };
            }
            _ = self.finish(channel, flags);
            return .served;
        }

        /// Nobody stops or starts the ring during the handler, so its phase holds between the critical sections.
        fn serve_ring(self: *Self, ring: u1, half: Half) void {
            const on_half = self.rings[ring].on_half;
            // It has up to the length of a half, too long for a critical section.
            on_half.function(on_half.context, half);
            const due = switch (half) {
                .ended => |ended| ended.half,
                .bus_error => return,
            };
            const other_half = self.arm_again(ring, due) orelse return;
            on_half.function(on_half.context, other_half);
            if (other_half == .bus_error) return;
            const cs = self.io.enter_critical_section();
            defer cs.leave();
            self.rings[ring].paused = true;
            self.begin_ring(ring, due);
        }

        /// A channel of the ring has a flag. Called in the critical section that found it.
        fn end_half(self: *Self, ring: u1) Half {
            const state = &self.rings[ring];
            const channel = rules.ring_channel(ring, state.next_ends);
            self.io.select_channel(channel);
            const flags = self.io.channel_flags();
            // If the other channel has ended before this one, nobody knows which half is whole.
            if (flags.transfer_error or !flags.complete or self.may_be_lost(channel)) {
                self.halt_ring(ring) catch {};
                return .bus_error;
            }
            self.io.clear_flags(channel, flags);
            const ended: Half = .{ .ended = .{ .half = state.next_ends, .paused = state.paused } };
            state.next_ends = 1 - state.next_ends;
            state.paused = false;
            // The owner may use the half from here on.
            self.io.barrier();
            return ended;
        }

        /// The owner is done with the half. If the other one has ended meanwhile, the ring has nothing to go on
        /// with, or its hardware has just begun with this half. The data sheet does not say which. So the ring
        /// stops, and what `on_half` has to hear next is returned.
        fn arm_again(self: *Self, ring: u1, half: u1) ?Half {
            const cs = self.io.enter_critical_section();
            defer cs.leave();
            const channel = rules.ring_channel(ring, half);
            const other = rules.ring_channel(ring, 1 - half);
            self.io.select_channel(channel);
            // The channel has disabled itself at the end of its block.
            if (!self.wait(.channel_disabled, channel) or !self.reset_selected(channel)) {
                self.quiet_ring(ring) catch {};
                return .bus_error;
            }
            self.arm_selected(&self.rings[ring]);
            self.io.select_channel(other);
            const flags = self.io.channel_flags();
            // An error is served in its turn.
            if (flags.transfer_error or !flags.complete) return null;

            self.quiet_ring(ring) catch return .bus_error;
            const lost = self.may_be_lost(other);
            self.recover() catch return .bus_error;
            self.set_ring_phase(ring, if (lost) .idle else .running);
            self.forget_ring_start(ring);
            self.io.barrier();
            return if (lost) .bus_error else .{ .ended = .{ .half = 1 - half, .paused = false } };
        }

        /// Called in the critical section that found the flags.
        fn finish(self: *Self, channel: u4, flags: Flags) Result {
            self.io.clear_flags(channel, flags);
            self.phases[channel] = .idle;
            self.started &= ~bit(channel);
            const result: Result = if (flags.transfer_error or self.may_be_lost(channel)) .bus_error else .done;
            if (flags.transfer_error) {
                self.note_failure(channel);
                // DS 20.6.2.8. An invalid descriptor leaves the channel enabled. A channel that does not
                // stop is stuck, but its transfer still ends with this one result.
                self.halt(channel) catch {};
            }
            const callback = self.callbacks[channel];
            // The owner may read the buffer from here on.
            self.io.barrier();
            if (callback) |on_done| on_done.function(on_done.context, result);
            return result;
        }

        /// Whether a transfer that reads as complete can be the one that the DMAC lost.
        fn may_be_lost(self: *Self, channel: u4) bool {
            if (self.failed != null or self.suspect[channel]) return true;
            // An error that has not been handled yet. Rings and claims are at the two ends, so this can pass all channels.
            var rest = self.started;
            var other: u4 = rules.channel_count - 1;
            while (rest != 0) : ({
                rest &= ~bit(other);
                other -%= 1;
            }) {
                if (rest & bit(other) == 0) continue;
                self.io.select_channel(other);
                if (self.io.channel_flags().transfer_error) return true;
            }
            return false;
        }

        /// Stops the channel, and ends the effect of a bus error. The channel ends idle or stuck.
        fn halt(self: *Self, channel: u4) error{Timeout}!void {
            self.phases[channel] = .stuck;
            try self.quiet(channel);
            try self.recover();
            self.phases[channel] = .idle;
            self.started &= ~bit(channel);
            self.io.barrier();
        }

        /// The same for both channels of a ring.
        fn halt_ring(self: *Self, ring: u1) error{Timeout}!void {
            try self.quiet_ring(ring);
            try self.recover();
            self.set_ring_phase(ring, .idle);
            self.forget_ring_start(ring);
            self.io.barrier();
        }

        fn forget_ring_start(self: *Self, ring: u1) void {
            for (channels_of(ring)) |channel| self.started &= ~bit(channel);
        }

        /// Leaves the ring stuck. The channel that waits stops first, so that the end of the other one starts
        /// nothing. The other one is tried even if the first one does not stop.
        fn quiet_ring(self: *Self, ring: u1) error{Timeout}!void {
            self.set_ring_phase(ring, .stuck);
            const moving = self.rings[ring].next_ends;
            const first = self.quiet(rules.ring_channel(ring, 1 - moving));
            try self.quiet(rules.ring_channel(ring, moving));
            try first;
        }

        /// Selects the channel, and disables and resets it.
        fn quiet(self: *Self, channel: u4) error{Timeout}!void {
            self.io.select_channel(channel);
            // DS 20.8.18. The reset is ignored until the beat in progress has cleared ENABLE.
            self.io.disable_channel();
            if (!self.wait(.channel_disabled, channel)) return error.Timeout;
            // Nobody has to have seen this error before.
            const flags = self.io.channel_flags();
            if (flags.transfer_error) {
                self.io.clear_flags(channel, flags);
                self.note_failure(channel);
            }
            // Not in the data sheet: a channel that is disabled while the DMAC reads its descriptor stays the
            // active one until another channel is served. After a bus error the recovery does this.
            if (self.failed == null and !self.io.reached(.channel_written_back, channel)) {
                try self.move_own_word();
                self.io.select_channel(channel);
            }
            if (!self.reset_selected(channel)) return error.Timeout;
        }

        fn reset_selected(self: *Self, channel: u4) bool {
            self.io.reset_channel();
            return self.wait(.channel_reset, channel);
        }

        /// After a bus error the DMAC completes the next transfer that it serves, on any channel, without
        /// copying anything. The data sheet does not mention it. This makes one word that nobody needs the
        /// next transfer.
        fn recover(self: *Self) error{Timeout}!void {
            if (self.failed == null) return;
            try self.move_own_word();
            // If the word is there, another channel was served first.
            if (self.scratch[1] == self.scratch[0]) self.suspect_running();
            self.failed = null;
        }

        /// Makes the DMAC serve another channel than the last one. When this returns, it holds the descriptor of no
        /// channel that was stopped before. Leaves its own channel selected.
        fn move_own_word(self: *Self) error{Timeout}!void {
            const channel = rules.own_channel;
            self.io.select_channel(channel);
            // It still runs if the last attempt has timed out.
            self.io.disable_channel();
            if (!self.wait(.channel_disabled, channel)) return error.Timeout;
            if (!self.reset_selected(channel)) return error.Timeout;
            self.scratch = .{ 1, 0 };
            self.descriptors[channel] = rules.encode(
                .{ .fixed = self.io.address_of(&self.scratch[0]) },
                .{ .fixed = self.io.address_of(&self.scratch[1]) },
                .word,
                1,
            ) catch unreachable;
            self.io.set_up_channel(.level3, .software);
            self.io.barrier();
            self.io.enable_channel();
            self.io.request_beat(channel);
            if (!self.wait(.channel_complete, channel)) return error.Timeout;
            if (!self.wait(.channel_written_back, channel)) return error.Timeout;
            self.io.barrier();
        }

        /// The recovery finds out only about one error, so one that still waits for it is settled here.
        fn note_failure(self: *Self, channel: u4) void {
            if (self.failed != null) self.suspect_running();
            self.failed = channel;
        }

        fn suspect_running(self: *Self) void {
            for (self.phases, &self.suspect) |phase, *suspect| {
                if (phase == .running) suspect.* = true;
            }
        }

        fn bit(channel: u4) u16 {
            return @as(u16, 1) << channel;
        }

        fn wait(self: *Self, comptime event: Wait, channel: u4) bool {
            for (0..wait_limit) |_| {
                if (self.io.reached(event, channel)) return true;
            }
            return false;
        }
    };
}

pub const Flags = packed struct(u2) {
    transfer_error: bool,
    complete: bool,

    fn any(flags: Flags) bool {
        return flags.transfer_error or flags.complete;
    }
};

const regs = microzig.chip.peripherals.DMAC;
const event_system = microzig.chip.peripherals.EVSYS;

const Registers = struct {
    fn enter_critical_section(_: Registers) microzig.interrupt.CriticalSection {
        return microzig.interrupt.enter_critical_section();
    }

    fn barrier(_: Registers) void {
        asm volatile ("" ::: .{ .memory = true });
    }

    fn address_of(_: Registers, pointer: *u32) usize {
        return @intFromPtr(pointer);
    }

    fn open_bus_gate(_: Registers) void {
        @import("clocks.zig").enable_bus(.dmac);
    }

    fn disable_controller(_: Registers) void {
        regs.CTRL.write_raw(0);
    }

    fn reset_controller(_: Registers) void {
        regs.CTRL.write_raw(1); // SWRST
    }

    fn enable_controller(_: Registers) void {
        regs.CTRL.write(.{
            .SWRST = 0,
            .DMAENABLE = 1,
            .CRCENABLE = 0,
            .LVLEN0 = 1,
            .LVLEN1 = 1,
            .LVLEN2 = 1,
            .LVLEN3 = 1,
        });
    }

    fn set_sections(_: Registers, base: *const anyopaque, write_back: *anyopaque) void {
        regs.BASEADDR.write_raw(@intFromPtr(base));
        regs.WRBADDR.write_raw(@intFromPtr(write_back));
    }

    fn set_quality_of_service(_: Registers) void {
        // DS 11.4.3. Lower levels add a wait cycle to every SRAM access. DS 20.8.7 gives two
        // different reset values, so the register is written.
        regs.QOSCTRL.write(.{ .WRBQOS = .MEDIUM, .FQOS = .MEDIUM, .DQOS = .MEDIUM });
    }

    fn enable_interrupt_line(_: Registers) void {
        if (comptime handler_installed()) microzig.interrupt.enable(.DMAC);
    }

    fn reached(_: Registers, comptime event: Wait, channel: u4) bool {
        return switch (event) {
            .controller_disabled => regs.CTRL.read().DMAENABLE == 0,
            .controller_reset => regs.CTRL.read().SWRST == 0,
            .channel_disabled => regs.CHCTRLA.read().ENABLE == 0,
            // DS 20.8.14. ABUSY clears when the DMAC has written its descriptor back.
            .channel_written_back => written_back: {
                const active = regs.ACTIVE.read();
                break :written_back active.ABUSY == 0 or active.ID != channel;
            },
            .channel_reset => regs.CHCTRLA.read().SWRST == 0,
            .channel_complete => regs.CHINTFLAG.read().TCMPL != 0,
        };
    }

    fn select_channel(_: Registers, channel: u4) void {
        regs.CHID.write(.{ .ID = channel });
    }

    fn disable_channel(_: Registers) void {
        regs.CHCTRLA.write(.{ .SWRST = 0, .ENABLE = 0 });
    }

    fn reset_channel(_: Registers) void {
        regs.CHCTRLA.write(.{ .SWRST = 1, .ENABLE = 0 });
    }

    fn enable_channel(_: Registers) void {
        regs.CHCTRLA.write(.{ .SWRST = 0, .ENABLE = 1 });
    }

    fn set_up_channel(registers: Registers, priority: Priority, trigger: Trigger) void {
        registers.write_control(priority, trigger, false);
    }

    fn set_up_ring_channel(registers: Registers, priority: Priority, trigger: Trigger) void {
        registers.write_control(priority, trigger, true);
    }

    fn write_control(_: Registers, priority: Priority, trigger: Trigger, in_ring: bool) void {
        regs.CHCTRLB.write(.{
            // DS 20.6.3.4. An event starts one block.
            .EVACT = if (in_ring) .CBLOCK else .NOACT,
            .EVIE = @intFromBool(in_ring),
            .EVOE = @intFromBool(in_ring),
            .LVL = @fromBackingInt(@backingInt(priority)),
            .TRIGSRC = @fromBackingInt(@backingInt(trigger)),
            .TRIGACT = .BEAT,
            .CMD = .NOACT,
        });
    }

    fn open_event_gate(_: Registers) void {
        @import("clocks.zig").open_bus(.evsys);
    }

    /// A software event passes only then (DS 24.6.2.9).
    fn request_event_clocks(_: Registers) void {
        event_system.CTRL.write(.{ .SWRST = 0, .GCLKREQ = 1 });
    }

    /// The clock of the CPU. A slower one doubles blocks.
    fn connect_event_clock(_: Registers, event_channel: u4) clock_channels.Error!void {
        const clocks = @import("clocks.zig");
        const first = @backingInt(clocks.Channel.EVSYS_0);
        try clocks.connect(@fromBackingInt(first + @as(u6, event_channel)), .GCLK0);
    }

    fn connect_event_user(_: Registers, user: u5, event_channel: u4) void {
        // DS 24.8.3. 0 is no channel.
        event_system.USER.write(.{ .USER = user, .CHANNEL = @fromBackingInt(@as(u5, event_channel) + 1) });
    }

    /// The path is the only one that the DMAC has (DS Table 24-2).
    fn connect_event_generator(_: Registers, event_channel: u4, generator: u7) void {
        event_system.CHANNEL.write(.{
            .CHANNEL = event_channel,
            .SWEVT = 0,
            .EVGEN = generator,
            .PATH = .RESYNCHRONIZED,
            .EDGSEL = .RISING_EDGE,
        });
    }

    /// DS 24.8.2. A write of these 16 bits leaves the route as it is.
    fn send_event(_: Registers, event_channel: u4) void {
        const Low = packed struct(u16) { CHANNEL: u4, reserved8: u4 = 0, SWEVT: u1, padding: u7 = 0 };
        const low: *volatile microzig.mmio.Mmio(Low) = @ptrCast(&event_system.CHANNEL);
        low.write(.{ .CHANNEL = event_channel, .SWEVT = 1 });
    }

    fn request_beat(_: Registers, channel: u4) void {
        regs.SWTRIGCTRL.write_raw(@as(u32, 1) << channel);
    }

    fn enable_channel_interrupts(_: Registers) void {
        regs.CHINTENSET.write(.{ .TERR = 1, .TCMPL = 1, .SUSP = 0 });
    }

    fn channel_flags(_: Registers) Flags {
        const flags = regs.CHINTFLAG.read();
        return .{ .transfer_error = flags.TERR != 0, .complete = flags.TCMPL != 0 };
    }

    /// DS 20.8.10. The lowest channel with a pending interrupt. Without one the number is 0.
    fn pending_interrupt(_: Registers) struct { u4, Flags } {
        const pending = regs.INTPEND.read();
        return .{ pending.ID, .{ .transfer_error = pending.TERR != 0, .complete = pending.TCMPL != 0 } };
    }

    fn clear_flags(_: Registers, channel: u4, flags: Flags) void {
        regs.INTPEND.write(.{
            .ID = channel,
            .TERR = @intFromBool(flags.transfer_error),
            .TCMPL = @intFromBool(flags.complete),
            .SUSP = 0,
            .FERR = 0,
            .BUSY = 0,
            .PEND = 0,
        });
    }
};
