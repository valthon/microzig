//! S31 RMT in RAM mode: one group, four TX and four RX channels, one 48-word
//! block each, whole-buffer done/error completion by polling or the shared
//! RMT interrupt. No threshold refill, wrap, loop, carrier or DMA.
//! TRM v0.2 §§32.3–32.4; IDF v6.1.1 esp_hal_rmt/rmt_hal.c:11-47 (group and
//! channel reset), esp_hal_rmt/esp32s31/include/hal/rmt_ll.h:75-720.
const std = @import("std");
const microzig = @import("microzig");
const shared = @import("shared-registers");
const clocks = @import("../clocks/esp32_s31.zig");
const dma_logic = @import("../gdma/s31.zig");
const items = @import("items.zig");
const logic = @import("s31.zig");
const route = @import("../interrupt_route_s31.zig");
const guard = @import("../primary_guard.zig");
const irq = microzig.cpu.interrupt;
const peripherals = microzig.chip.peripherals;
const RMT = peripherals.RMT;

pub const Item = items.Item;
pub const block_words = items.block_words;
pub const encode_ws2812 = items.encode_ws2812;
pub const Channel = logic.Channel;
pub const Direction = logic.Direction;
pub const Phase = logic.Phase;
pub const Outcome = logic.Outcome;
pub const Completion = logic.Completion;
pub const TxConfig = logic.TxConfig;
pub const RxConfig = logic.RxConfig;
pub const Ws2812Timing = logic.Ws2812Timing;
pub const pack_ws2812 = logic.pack_ws2812;
pub const decode_ws2812 = logic.decode_ws2812;
pub const Error = logic.Error || clocks.LeaseError || error{ ClockUpdateTimeout, UnsupportedRate, InvalidInterrupt, InvalidDeadline, SystimerUnavailable };

const Budget = dma_logic.Budget;

// The generated INT_* layout must match the LL event bits (rmt_ll.h:41-48).
comptime {
    const Raw = @TypeOf(RMT.INT_RAW.read());
    std.debug.assert(@bitOffsetOf(Raw, "CH0_TX_END_INT_RAW") == 0);
    std.debug.assert(@bitOffsetOf(Raw, "CH0_ERR_INT_RAW") == 4);
    std.debug.assert(@bitOffsetOf(Raw, "CH0_TX_THR_EVENT_INT_RAW") == 8);
    std.debug.assert(@bitOffsetOf(Raw, "CH0_TX_LOOP_INT_RAW") == 12);
    std.debug.assert(@bitOffsetOf(Raw, "CH4_RX_END_INT_RAW") == 16);
    std.debug.assert(@bitOffsetOf(Raw, "CH4_ERR_INT_RAW") == 20);
    std.debug.assert(@bitOffsetOf(Raw, "CH4_RX_THR_EVENT_INT_RAW") == 24);
    std.debug.assert(@bitOffsetOf(@TypeOf(RMT.CH4STATUS.read()), "MEM_FULL_CH") == 26);
}

// Routing for the shared RMT source; published by claim after storage is set.
var group_owner: ?*Group = null;
var tx_owners: [logic.channel_count]?*Tx = @splat(null);
var rx_owners: [logic.channel_count]?*Rx = @splat(null);

fn tick() error{SystimerUnavailable}!u52 {
    return microzig.hal.systimer.unit(0).try_read() catch return error.SystimerUnavailable;
}

/// One RAM word in NONFIFO addressing: RMT base + 0x800 + 4 × word, block b
/// at word 48 × b (TRM §32.3.2.3; IDF soc/esp32s31/ld/esp32s31.peripherals.ld:21-22).
fn ram(index: usize) *volatile u32 {
    return @ptrFromInt(@intFromPtr(RMT) + 0x800 + index * 4);
}

fn channels_owned() bool {
    for (tx_owners) |owner| if (owner != null) return true;
    for (rx_owners) |owner| if (owner != null) return true;
    return false;
}

fn interrupt_enable(clear: u32, set: u32) void {
    shared.update(shared.VolatileWord{ .ptr = &RMT.INT_ENA.raw }, clear, set);
}

const ClockFields = struct { source: u2, integral: u8, numerator: u8, denominator: u8 };

/// HP_SYS_CLKRST RMT_CTRL0 also holds the lease's gate and reset bits:
/// read-modify-write under the mask (rmt_ll.h:165-200).
fn set_clock(fields: ClockFields) void {
    shared.modify(&peripherals.HP_SYS_CLKRST.RMT_CTRL0, .{
        .REG_RMT_CLK_SRC_SEL = fields.source,
        .REG_RMT_CLK_DIV_NUM = fields.integral,
        .REG_RMT_CLK_DIV_NUMERATOR = fields.numerator,
        .REG_RMT_CLK_DIV_DENOMINATOR = fields.denominator,
    });
}

fn read_clock() ClockFields {
    const word = peripherals.HP_SYS_CLKRST.RMT_CTRL0.read();
    return .{
        .source = word.REG_RMT_CLK_SRC_SEL,
        .integral = word.REG_RMT_CLK_DIV_NUM,
        .numerator = word.REG_RMT_CLK_DIV_NUMERATOR,
        .denominator = word.REG_RMT_CLK_DIV_DENOMINATOR,
    };
}

/// rmt_hal_init (rmt_hal.c:11-21): RAM powered by the PMU and shut down only
/// in low-power stages, NONFIFO APB access, every event masked and cleared,
/// no synchronous TX group.
fn setup_group() void {
    shared.modify(&peripherals.HP_SYS.RMT_MEM_LP_CTRL, .{ .RMT_MEM_LP_EN = 0, .RMT_MEM_LP_FORCE_CTRL = 0, .RMT_MEM_LP_MODE = 2 });
    shared.modify(&RMT.SYS_CONF, .{ .APB_FIFO_MASK = 1 });
    RMT.INT_ENA.write_raw(0);
    RMT.INT_CLR.write_raw(0xffff_ffff);
    shared.modify(&RMT.TX_SIM, .{ .CH0 = 0, .CH1 = 0, .CH2 = 0, .CH3 = 0, .EN = 0 });
}

/// Group owner: clock lease, XTAL group clock divided by one, RAM power and
/// the optional shared interrupt line. Keep the group stationary while claimed.
/// The caller must serialize calls across tasks on handles sharing the group.
pub const Group = struct {
    lease: clocks.PeripheralLease = .{},
    interrupt: ?microzig.cpu.Interrupt = null,
    previous_priority: irq.Priority = undefined,
    /// Group clock fields and RAM power control found at init, restored at deinit.
    previous_clock: ClockFields = undefined,
    previous_memory_power: u32 = undefined,
    isr_count: u32 = 0,
    faulted: bool = false,

    /// Claim the RMT clock, reset the group (no other lease may hold it) and
    /// select XTAL / 1. A supplied line must have `interrupt_handler` installed
    /// in the application's core-0 vector table.
    pub fn init(self: *Group, interrupt: ?microzig.cpu.Interrupt) Error!void {
        guard.require_primary();
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        if (irq.current_level() != 0) return error.Busy;
        if (group_owner != null) return error.Busy;
        if (interrupt) |line| try route.check_available(.rmt, line);
        try self.lease.claim(.rmt, .xtal);
        errdefer self.lease.deinit() catch {};
        // rmt_common.c:44-45 resets the group when its first user arrives.
        try self.lease.reset();
        self.interrupt = interrupt;
        self.isr_count = 0;
        self.previous_clock = read_clock();
        self.previous_memory_power = peripherals.HP_SYS.RMT_MEM_LP_CTRL.raw;
        // rmt_common.c:212: integral 1, denominator 1, numerator 0.
        set_clock(.{ .source = 0, .integral = 0, .numerator = 0, .denominator = 1 });
        setup_group();
        self.faulted = false;
        group_owner = self;
        if (interrupt) |line| {
            self.previous_priority = irq.get_priority(line);
            irq.disable(line);
            irq.clear_pending(line);
            irq.set_type(line, .level);
            irq.set_priority(line, .lowest);
            irq.map(.rmt, line);
            irq.enable(line);
        }
    }

    /// rmt_sclk in Hz: XTAL divided by one.
    pub fn rate_hz(self: *Group) Error!u32 {
        guard.require_primary();
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        if (group_owner != self) return error.Unavailable;
        return self.lease.rate_hz;
    }

    /// Reports reset failure as fault; the group has no generation.
    pub fn status(self: *Group) Error!Phase {
        guard.require_primary();
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        return if (group_owner == self) (if (self.faulted) .fault else .ready) else .off;
    }

    pub fn interrupts_seen(self: *Group) Error!u32 {
        guard.require_primary();
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        if (group_owner != self) return error.Unavailable;
        return self.isr_count;
    }

    /// Group reset; admitted only while no channel is claimed.
    pub fn recover(self: *Group) Error!void {
        guard.require_primary();
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        if (group_owner != self) return error.Unavailable;
        if (channels_owned()) return error.Busy;
        try self.lease.check_reset();
        self.faulted = true;
        try self.lease.reset();
        setup_group();
        self.faulted = false;
        if (self.interrupt) |line| irq.clear_pending(line);
    }

    /// Release the group once every channel is released.
    pub fn deinit(self: *Group) Error!void {
        guard.require_primary();
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        if (group_owner != self) return;
        if (channels_owned()) return error.Busy;
        RMT.INT_ENA.write_raw(0);
        RMT.INT_CLR.write_raw(0xffff_ffff);
        if (self.interrupt) |line| {
            irq.disable(line);
            irq.map(.rmt, null);
            irq.clear_pending(line);
            irq.set_priority(line, self.previous_priority);
        }
        group_owner = null;
        peripherals.HP_SYS.RMT_MEM_LP_CTRL.raw = self.previous_memory_power;
        set_clock(self.previous_clock);
        try self.lease.deinit();
        self.* = .{};
    }

    /// ISR for the shared RMT source: records each claimed channel's done and
    /// error events, masks and acknowledges events nobody owns.
    pub fn interrupt_handler(_: *microzig.cpu.TrapFrame) callconv(.c) void {
        guard.require_primary();
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        const group = group_owner orelse {
            // No owner: park the route without touching an ungated peripheral.
            irq.map(.rmt, null);
            return;
        };
        group.isr_count +|= 1;
        // A sibling can interrupt while foreground owns a disabled channel's RAM.
        const pending = RMT.INT_ST.raw;
        var owned: u32 = 0;
        for (tx_owners) |owner| {
            const tx = owner orelse continue;
            const events = tx.events();
            if (pending & (events.done | events.failed) != 0) tx.record_locked();
            owned |= events.all;
        }
        for (rx_owners) |owner| {
            const rx = owner orelse continue;
            const events = rx.events();
            if (pending & (events.done | events.failed) != 0) rx.record_locked();
            owned |= events.all;
        }
        const stale = RMT.INT_ST.raw & ~owned;
        if (stale != 0) {
            interrupt_enable(stale, 0);
            RMT.INT_CLR.write_raw(stale);
        }
    }
};

/// Last generation's hardware evidence. Event registers are captured before
/// acknowledgement or quiescing; completion survives consumption by poll.
pub const Diagnostics = struct {
    raw: u32 = 0,
    channel_status: u32 = 0,
    completion: ?Completion = null,
    latched: bool = false,
    items: ?u16 = null,
};

/// Stationary caller storage for one claimed transmit channel.
/// The caller must serialize calls across tasks on handles sharing the group.
pub const Tx = Handle(.tx);
/// Stationary caller storage for one claimed receive channel.
/// The caller must serialize calls across tasks on handles sharing the group.
pub const Rx = Handle(.rx);

/// Stationary caller storage for one channel of one direction.
fn Handle(comptime direction: Direction) type {
    return struct {
        const Self = @This();
        pub const Config = if (direction == .tx) TxConfig else RxConfig;
        const owners = if (direction == .tx) &tx_owners else &rx_owners;

        diagnostic: Diagnostics = .{},
        group: ?*Group = null,
        channel: Channel = 0,
        machine: logic.Machine = .{},
        config: Config = .{},
        /// RX destination of at least one block, held until the terminal is published.
        buffer: if (direction == .rx) []Item else void = if (direction == .rx) &.{} else {},

        fn events(self: *const Self) logic.Events {
            return logic.events(direction, self.channel);
        }

        fn owned(self: *Self) Error!void {
            if (owners[self.channel] != self) return error.Unavailable;
        }

        /// TX n: CHnCONF0. RX m: CH(4+m)CONF0 and CONF1, the block numbering of `logic.block`.
        fn modify_conf0(self: *const Self, fields: anytype) void {
            switch (self.channel) {
                inline else => |c| shared.modify(&@field(RMT, std.fmt.comptimePrint("CH{d}CONF0", .{@as(u3, logic.block(direction, c))})), fields),
            }
        }

        fn modify_conf1(self: *const Self, fields: anytype) void {
            switch (self.channel) {
                inline else => |c| shared.modify(&@field(RMT, std.fmt.comptimePrint("CH{d}CONF1", .{@as(u3, logic.block(.rx, c))})), fields),
            }
        }

        /// CONF_UPDATE is a write trigger (TRM §32.3.6, registers
        /// 32.3/32.5). Observe the FSM in CHnSTATUS (registers 32.9/32.10).
        /// Zero is the reset state and the state observed at RX END.
        fn channel_idle(self: *const Self) bool {
            return switch (self.channel) {
                inline else => |c| @field(RMT, std.fmt.comptimePrint("CH{d}STATUS", .{@as(u3, logic.block(direction, c))})).read().STATE_CH == 0,
            };
        }

        fn writer_offset(self: *const Self) u10 {
            return switch (self.channel) {
                inline else => |c| @field(RMT, std.fmt.comptimePrint("CH{d}STATUS", .{@as(u3, logic.block(.rx, c))})).read().MEM_WADDR_EX_CH,
            };
        }

        fn word(self: *const Self, index: usize) *volatile u32 {
            return ram(@as(usize, logic.block(direction, self.channel)) * block_words + index);
        }

        /// Request channel stop and mask its events; events stay latched for
        /// the caller to record. TX: rmt_ll.h:283-288. RX: rmt_ll.h:575-580.
        fn quiesce(self: *const Self) void {
            if (direction == .tx) {
                self.modify_conf0(.{ .TX_STOP_CH = 1 });
                self.modify_conf0(.{ .CONF_UPDATE_CH = 1 });
            } else {
                self.modify_conf1(.{ .RX_EN_CH = 0 });
                self.modify_conf1(.{ .CONF_UPDATE_CH = 1 });
            }
            interrupt_enable(self.events().all, 0);
        }

        /// Reset the RAM pointers (rmt_ll.h:243-246, 548-551).
        fn reset_pointer(self: *const Self) void {
            if (direction == .tx) {
                self.modify_conf0(.{ .MEM_RD_RST_CH = 1, .APB_MEM_RST_CH = 1 });
                self.modify_conf0(.{ .MEM_RD_RST_CH = 0, .APB_MEM_RST_CH = 0 });
            } else {
                self.modify_conf1(.{ .MEM_WR_RST_CH = 1, .APB_MEM_RST_CH = 1 });
                self.modify_conf1(.{ .MEM_WR_RST_CH = 0, .APB_MEM_RST_CH = 0 });
            }
        }

        /// rmt_hal_tx/rx_channel_reset (rmt_hal.c:31-47): divider counter,
        /// RAM pointers, and the channel's events masked and cleared.
        fn reset_channel(self: *const Self) void {
            const bit = @as(u32, 1) << logic.block(direction, self.channel);
            RMT.REF_CNT_RST.raw = RMT.REF_CNT_RST.raw | bit;
            self.reset_pointer();
            interrupt_enable(self.events().all, 0);
            RMT.INT_CLR.write_raw(self.events().all);
        }

        /// One block, no wrap, loop or carrier (CARRIER_EN resets to 1).
        fn program(self: *const Self) void {
            if (direction == .tx) {
                self.modify_conf0(.{
                    .DIV_CNT_CH = self.config.divider,
                    .IDLE_OUT_EN_CH = 1,
                    .IDLE_OUT_LV_CH = self.config.idle_level,
                    .MEM_SIZE_CH = 1,
                    .CARRIER_EN_CH = 0,
                    .MEM_TX_WRAP_EN_CH = 0,
                    .TX_CONTI_MODE_CH = 0,
                });
                self.modify_conf0(.{ .CONF_UPDATE_CH = 1 });
            } else {
                self.modify_conf0(.{
                    .DIV_CNT_CH = self.config.divider,
                    .IDLE_THRES_CH = self.config.idle_threshold,
                    .MEM_SIZE_CH = 1,
                    .CARRIER_EN_CH = 0,
                });
                self.modify_conf1(.{
                    .RX_FILTER_EN_CH = @intFromBool(self.config.filter_threshold != 0),
                    .RX_FILTER_THRES_CH = self.config.filter_threshold,
                    .MEM_RX_WRAP_EN_CH = 0,
                    .MEM_OWNER_CH = 1,
                });
                self.modify_conf1(.{ .CONF_UPDATE_CH = 1 });
            }
        }

        fn validate(config: Config) Error!void {
            if (direction == .rx) try logic.validate_rx(config);
        }

        /// Claim a channel of an initialized group and apply `config`.
        pub fn claim(self: *Self, group: *Group, channel: Channel, config: Config) Error!void {
            guard.require_primary();
            if (irq.current_level() != 0) return error.Busy;
            try validate(config);
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            if (group_owner != group) return error.Unavailable;
            if (group.faulted) return error.Failed;
            if (owners[channel] != null) return error.Busy;
            if (self.machine.phase != .off) return error.Busy;
            try self.machine.claim();
            self.diagnostic = .{};
            self.group = group;
            self.channel = channel;
            self.config = config;
            self.quiesce();
            self.reset_channel();
            self.program();
            owners[channel] = self;
        }

        pub fn configure(self: *Self, config: Config) Error!void {
            guard.require_primary();
            if (irq.current_level() != 0) return error.Busy;
            try validate(config);
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            try self.owned();
            self.record_locked();
            try self.machine.configure();
            self.config = config;
            self.program();
        }

        /// Enable done and error delivery when the group has a line.
        fn arm_events(self: *Self) void {
            const ev = self.events();
            interrupt_enable(ev.all, 0);
            RMT.INT_CLR.write_raw(ev.all);
            const group = self.group orelse return;
            if (group.interrupt) |line| {
                irq.clear_pending(line);
                interrupt_enable(0, ev.done | ev.failed);
            }
        }

        pub const start = if (direction == .tx) start_tx else start_rx;

        /// Send `codes` up to and including their first zero duration. The
        /// codes are copied into channel RAM before the transmitter starts.
        fn start_tx(self: *Self, codes: []const Item) Error!u64 {
            guard.require_primary();
            if (irq.current_level() != 0) return error.Busy;
            const end = try logic.validate_tx(codes);
            const generation = reserve: {
                const cs = microzig.interrupt.enter_critical_section();
                defer cs.leave();
                try self.owned();
                const generation = try self.machine.start();
                self.diagnostic = .{};
                self.reset_pointer();
                break :reserve generation;
            };
            for (codes[0 .. end + 1], 0..) |code, index| self.word(index).* = @bitCast(code);
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            self.arm_events();
            // rmt_ll.h:269-274: update the configuration, then start.
            self.modify_conf0(.{ .CONF_UPDATE_CH = 1 });
            self.modify_conf0(.{ .TX_START_CH = 1 });
            return generation;
        }

        /// Receive into `buffer` (at least one block) until the line idles,
        /// a channel error occurs or the caller stops. On S31 rev v0.0,
        /// filling RAM stops writes but produces no terminal notification;
        /// idle END with MEM_FULL reports failed. This differs from TRM v0.2
        /// §32.3.5.1; see the RMT section of the design doc.
        /// Continuous input can therefore keep RX active indefinitely.
        /// Callers must enforce a deadline and stop RX if no terminal arrives.
        fn start_rx(self: *Self, buffer: []Item) Error!u64 {
            guard.require_primary();
            if (irq.current_level() != 0) return error.Busy;
            if (buffer.len < block_words) return error.BufferFull;
            const generation = reserve: {
                const cs = microzig.interrupt.enter_critical_section();
                defer cs.leave();
                try self.owned();
                const generation = try self.machine.start();
                self.diagnostic = .{};
                self.buffer = buffer;
                // APB owns the block during the clear (TRM §32.3.2.2).
                self.modify_conf1(.{ .MEM_OWNER_CH = 0 });
                break :reserve generation;
            };
            // A word the receiver never writes reads as an end marker.
            for (0..block_words) |index| self.word(index).* = 0;
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            self.reset_pointer();
            self.modify_conf1(.{ .MEM_OWNER_CH = 1 });
            self.arm_events();
            self.modify_conf1(.{ .RX_EN_CH = 1 });
            self.modify_conf1(.{ .CONF_UPDATE_CH = 1 });
            return generation;
        }

        /// Record this channel's latched done and error events. Caller holds
        /// the critical section. Requests stop when the generation ends.
        fn record_locked(self: *Self) void {
            const ev = self.events();
            const interrupt_raw = RMT.INT_RAW.raw;
            const raw = interrupt_raw & (ev.done | ev.failed);
            if (raw == 0) return;
            const channel_status = self.read_channel_status();
            if (self.machine.phase == .active or self.machine.phase == .stopping or self.machine.phase == .draining) {
                self.diagnostic.raw |= interrupt_raw;
                self.diagnostic.channel_status = channel_status;
                self.diagnostic.latched = true;
            }
            RMT.INT_CLR.write_raw(raw);
            const was_active = self.machine.phase == .active;
            self.machine.reconcile(logic.terminal_snapshot(direction, self.channel, raw, channel_status));
            if (was_active and self.machine.phase != .active) self.quiesce();
        }

        /// Once the channel is idle, copy frozen RX data and publish.
        fn service(self: *Self) Error!void {
            const count = freeze: {
                const cs = microzig.interrupt.enter_critical_section();
                defer cs.leave();
                try self.owned();
                self.record_locked();
                const phase = self.machine.phase;
                if (phase != .draining and phase != .stopping) return;
                if (!self.channel_idle()) return;
                // An event that latched while the channel stopped still counts.
                self.record_locked();
                if (direction == .tx) {
                    self.machine.reconcile(.{ .idle = 0 });
                    return;
                }
                const count = logic.rx_length(self.writer_offset(), self.channel) catch {
                    self.machine.failed_stop();
                    return;
                };
                // rmt_rx.c:652-655: the APB bus owns the block while copying.
                self.modify_conf1(.{ .MEM_OWNER_CH = 0 });
                break :freeze count;
            };
            for (self.buffer[0..logic.rx_copy_words(count)], 0..) |*code, index| code.* = @bitCast(self.word(index).*);
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            self.modify_conf1(.{ .MEM_OWNER_CH = 1 });
            self.record_locked();
            self.machine.reconcile(.{ .idle = count });
        }

        fn read_channel_status(self: *const Self) u32 {
            return switch (self.channel) {
                inline else => |c| @field(RMT, std.fmt.comptimePrint("CH{d}STATUS", .{@as(u3, logic.block(direction, c))})).raw,
            };
        }

        /// Non-consuming snapshot; does not acknowledge or service hardware.
        pub fn diagnostics(self: *Self) Error!Diagnostics {
            guard.require_primary();
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            try self.owned();
            var snapshot = self.diagnostic;
            if (!snapshot.latched) {
                snapshot.raw = RMT.INT_RAW.raw;
                snapshot.channel_status = self.read_channel_status();
            }
            if (self.machine.terminal) |completion| snapshot.completion = completion;
            if (direction == .rx) snapshot.items = logic.rx_length(self.writer_offset(), self.channel) catch null;
            return snapshot;
        }

        pub fn status(self: *Self) Error!Phase {
            guard.require_primary();
            if (irq.current_level() != 0) return error.Busy;
            try self.service();
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            return self.machine.phase;
        }

        pub fn poll(self: *Self) Error!?Completion {
            guard.require_primary();
            if (irq.current_level() != 0) return error.Busy;
            try self.service();
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            if (self.machine.phase == .fault) return null;
            const completion = self.machine.poll();
            if (completion) |value| self.diagnostic.completion = value;
            return completion;
        }

        pub fn cancel(self: *Self) Error!void {
            guard.require_primary();
            if (irq.current_level() != 0) return error.Busy;
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            try self.owned();
            // Done or error may have latched since the last service. Capture
            // it before cancellation assigns an outcome, under this same mask.
            self.record_locked();
            const was_active = self.machine.phase == .active;
            try self.machine.cancel();
            if (!was_active) return;
            self.quiesce();
            self.record_locked();
        }

        /// Cancel and drain within the given budget. If SYSTIMER fails after
        /// cancellation, status or poll can still finish draining.
        pub fn stop(self: *Self, timeout_us: u32, poll_limit: u32) Error!void {
            guard.require_primary();
            if (irq.current_level() != 0) return error.Busy;
            {
                const cs = microzig.interrupt.enter_critical_section();
                defer cs.leave();
                try self.owned();
            }
            var budget = Budget.init(try tick(), timeout_us, poll_limit, microzig.hal.systimer.ticks_per_us()) catch return error.InvalidDeadline;
            try self.cancel();
            while (true) {
                const phase = try self.status();
                if (phase == .fault) return error.Failed;
                const stop_now = try tick();
                if (phase == .ready) {
                    if (budget.expired(stop_now)) return error.Failed;
                    return;
                }
                if (budget.expired(stop_now)) {
                    const cs = microzig.interrupt.enter_critical_section();
                    defer cs.leave();
                    self.machine.failed_stop();
                    return error.Failed;
                }
            }
        }

        /// Channel reset; siblings and the group are untouched, so it is
        /// always exclusive for this channel.
        pub fn recover(self: *Self) Error!void {
            guard.require_primary();
            if (irq.current_level() != 0) return error.Busy;
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            try self.owned();
            switch (self.machine.phase) {
                .active, .draining, .stopping => return error.Busy,
                .ready => if (self.machine.terminal != null) return error.Busy,
                .off, .fault => {},
            }
            if (!self.channel_idle()) return error.Failed;
            self.reset_channel();
            self.program();
            try self.machine.recover(true);
        }

        pub fn deinit(self: *Self) Error!void {
            guard.require_primary();
            if (irq.current_level() != 0) return error.Busy;
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            if (owners[self.channel] != self) return;
            self.record_locked();
            try self.machine.deinit();
            self.quiesce();
            RMT.INT_CLR.write_raw(self.events().all);
            owners[self.channel] = null;
            self.* = .{};
        }
    };
}
