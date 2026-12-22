//! Owner of the DMA controller's channels. See docs/design/samd21-dmac.md.
//! "DS" is DS40001882L.
const microzig = @import("microzig");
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
        if (comptime !handler_installed())
            @compileError("a DMA callback needs `.DMAC = .{ .c = hal.dmac.interrupt }` in microzig_options.interrupts");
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
    /// that beat has started can be lost, also through a `trigger` of another channel: the register has
    /// one bit for each channel, and a write of 0 clears it (DS 20.8.8).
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

/// Install it as `microzig_options.interrupts.DMAC`.
pub fn interrupt() callconv(.c) void {
    controller.interrupt();
}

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
        /// Source and destination of the transfer that is there to be lost.
        scratch: [2]u32 = @splat(0),

        pub fn claim(self: *Self) error{ NoChannel, Timeout }!u4 {
            const cs = self.io.enter_critical_section();
            defer cs.leave();
            if (!self.ready) {
                try self.set_up();
                self.ready = true;
            }
            const channel = rules.choose_channel(&self.phases) orelse return error.NoChannel;
            self.phases[channel] = .idle;
            return channel;
        }

        fn set_up(self: *Self) error{Timeout}!void {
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
        }

        pub fn release(self: *Self, channel: u4) void {
            const cs = self.io.enter_critical_section();
            defer cs.leave();
            if (self.phases[channel] != .idle) @panic("released a DMA channel that is not idle");
            self.phases[channel] = .free;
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

        pub fn interrupt(self: *Self) void {
            for (0..results_per_interrupt) |_| {
                const cs = self.io.enter_critical_section();
                defer cs.leave();
                const channel, const flags = self.io.pending_interrupt();
                if (!flags.any()) return;
                switch (self.phases[channel]) {
                    .running => {
                        // Without a callback the channel has no interrupt, and its owner polls.
                        if (self.callbacks[channel] == null) return;
                        _ = self.finish(channel, flags);
                    },
                    .free, .idle, .stuck => {
                        if (flags.transfer_error) self.failed = channel;
                        self.io.clear_flags(channel, flags);
                    },
                }
            }
        }

        /// Called in the critical section that found the flags.
        fn finish(self: *Self, channel: u4, flags: Flags) Result {
            self.io.clear_flags(channel, flags);
            self.phases[channel] = .idle;
            self.started &= ~bit(channel);
            const result: Result = if (flags.transfer_error or self.may_be_lost(channel)) .bus_error else .done;
            if (flags.transfer_error) {
                self.failed = channel;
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
            // An error that has not been handled yet. The claims run downward, so this is short.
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

        /// Selects the channel, disables and resets it, and ends the effect of a bus error. The channel
        /// ends idle or stuck.
        fn halt(self: *Self, channel: u4) error{Timeout}!void {
            self.phases[channel] = .stuck;
            self.io.select_channel(channel);
            // DS 20.8.18. The reset is ignored until the beat in progress has cleared ENABLE.
            self.io.disable_channel();
            if (!self.wait(.channel_disabled, channel)) return error.Timeout;
            // Nobody has to have seen this error before.
            if (self.io.channel_flags().transfer_error) self.failed = channel;
            // After a bus error ABUSY stays set, whatever happens to the channel.
            if (self.failed != channel and !self.wait(.channel_written_back, channel)) return error.Timeout;
            self.io.reset_channel();
            if (!self.wait(.channel_reset, channel)) return error.Timeout;
            if (self.failed != null) try self.lose_transfer(channel);
            self.phases[channel] = .idle;
            self.started &= ~bit(channel);
            self.io.barrier();
        }

        /// After a bus error the DMAC completes the next transfer that it serves, on any channel, without
        /// copying anything. The data sheet does not mention it. This makes one word that nobody needs the
        /// next transfer. The channel is selected and reset.
        fn lose_transfer(self: *Self, channel: u4) error{Timeout}!void {
            const lost = 0;
            const copied = 1;
            self.scratch = .{ copied, lost };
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
            self.io.reset_channel();
            if (!self.wait(.channel_reset, channel)) return error.Timeout;
            self.io.barrier();
            if (self.scratch[1] == copied) {
                // Another channel was served first.
                for (self.phases, &self.suspect) |phase, *suspect| {
                    if (phase == .running) suspect.* = true;
                }
            }
            self.failed = null;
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

    fn set_up_channel(_: Registers, priority: Priority, trigger: Trigger) void {
        regs.CHCTRLB.write(.{
            .EVACT = .NOACT,
            .EVIE = 0,
            .EVOE = 0,
            .LVL = @fromBackingInt(@backingInt(priority)),
            .TRIGSRC = @fromBackingInt(@backingInt(trigger)),
            .TRIGACT = .BEAT,
            .CMD = .NOACT,
        });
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
