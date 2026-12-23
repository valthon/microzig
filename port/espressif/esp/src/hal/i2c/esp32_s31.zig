//! S31 HP I2C0/I2C1 master: 7-bit addresses, polled FIFO command lists,
//! combined write/read with repeated START, stop and recovery. No slave,
//! LP I2C, interrupt line or DMA (no GDMA attachment; TRM v0.2 §26.3).
//! TRM v0.2 §§26.4–26.6; IDF v6.1.1 esp_hal_i2c/i2c_hal.c:39-50 (master
//! init), esp_hal_i2c/esp32s31/include/hal/i2c_ll.h:104-245 (clock and
//! timing), esp_driver_i2c/i2c_master.c:56-150,588-605 (bus clear, FSM
//! reset, NACK STOP).
const std = @import("std");
const microzig = @import("microzig");
const shared = @import("shared-registers");
const clocks = @import("../clocks/esp32_s31.zig");
const dma_logic = @import("../gdma/s31.zig");
const logic = @import("s31.zig");
const guard = @import("../primary_guard.zig");
const irq = microzig.cpu.interrupt;
const peripherals = microzig.chip.peripherals;
const base = microzig.drivers.base;
const Duration = microzig.drivers.time.Duration;
const Pin = microzig.hal.gpio.Pin;
const signals = microzig.hal.gpio.signals;

pub const Instance = logic.Instance;
pub const Phase = logic.Phase;
pub const Outcome = logic.Outcome;
pub const Completion = logic.Completion;
pub const Address = base.I2C_Device.Address;
/// INT_RAW bits that report a timeout (TRM v0.2 §26.7 events).
pub const timeout_events = logic.events.timeouts;
pub const BusError = logic.Error || clocks.LeaseError || error{ ClockUpdateTimeout, UnsupportedRate, InvalidDeadline, SystimerUnavailable };
/// The blocking aliases' set, as `hal.i2c.Error` on C3/C6/H2: drivers.zig
/// I2C_Device and I2C_DatagramDevice match on it. `ArbitrationLost` is unexpected
/// with arbitration detection disabled.
pub const Error = base.I2C_Device.Error || error{ FifoExceeded, ArbitrationLost, ExecutionIncomplete, CommandNumberExceeded };
pub const Config = struct { frequency: u32 = 100_000 };
/// Blocking aliases with a null timeout use this deadline.
pub const default_timeout_us = 1_000_000;

const Budget = dma_logic.Budget;
const Launch = enum { untimed, allowed, expired };
const ListKind = enum { first, continuation };

fn deadline_expired(budget: *const Budget) bool {
    var check = budget.*;
    return check.expired(tick() catch check.start +% check.ticks);
}
const Regs = microzig.chip.types.peripherals.I2C0;

comptime {
    const Raw = @TypeOf(peripherals.I2C0.INT_RAW.read());
    std.debug.assert(@as(u32, 1) << @bitOffsetOf(Raw, "END_DETECT_INT_RAW") == logic.events.end_detect);
    std.debug.assert(@as(u32, 1) << @bitOffsetOf(Raw, "ARBITRATION_LOST_INT_RAW") == logic.events.arbitration_lost);
    std.debug.assert(@as(u32, 1) << @bitOffsetOf(Raw, "TRANS_COMPLETE_INT_RAW") == logic.events.trans_complete);
    std.debug.assert(@as(u32, 1) << @bitOffsetOf(Raw, "TIME_OUT_INT_RAW") == logic.events.time_out);
    std.debug.assert(@as(u32, 1) << @bitOffsetOf(Raw, "NACK_INT_RAW") == logic.events.nack);
    std.debug.assert(@as(u32, 1) << @bitOffsetOf(Raw, "SCL_ST_TO_INT_RAW") == logic.events.scl_st_to);
    std.debug.assert(@as(u32, 1) << @bitOffsetOf(Raw, "SCL_MAIN_ST_TO_INT_RAW") == logic.events.scl_main_st_to);
    std.debug.assert(@as(u32, 1) << @bitOffsetOf(Raw, "RXFIFO_OVF_INT_RAW") == logic.events.rx_fifo_overflow);
    std.debug.assert(@as(u32, 1) << @bitOffsetOf(Raw, "MST_TXFIFO_UDF_INT_RAW") == logic.events.tx_fifo_underflow);
    std.debug.assert(@TypeOf(peripherals.I2C1) == @TypeOf(peripherals.I2C0));
}

var owners: [2]?*Bus = @splat(null);

fn tick() BusError!u52 {
    return microzig.hal.systimer.unit(0).try_read() catch return error.SystimerUnavailable;
}

fn regs(instance: Instance) *volatile Regs {
    return switch (instance) {
        .i2c0 => peripherals.I2C0,
        .i2c1 => peripherals.I2C1,
    };
}

const ClockFields = struct { source: u1, integral: u8, numerator: u8, denominator: u8 };

/// HP_SYS_CLKRST I2Cn_CTRL0 also holds the lease's gate and reset bits:
/// read-modify-write under the mask (i2c_ll.h:186-245, 843-875).
fn set_clock(instance: Instance, fields: ClockFields) void {
    const clkrst = peripherals.HP_SYS_CLKRST;
    switch (instance) {
        .i2c0 => shared.modify(&clkrst.I2C0_CTRL0, .{
            .REG_I2C0_CLK_SRC_SEL = fields.source,
            .REG_I2C0_CLK_DIV_NUM = fields.integral,
            .REG_I2C0_CLK_DIV_NUMERATOR = fields.numerator,
            .REG_I2C0_CLK_DIV_DENOMINATOR = fields.denominator,
        }),
        .i2c1 => shared.modify(&clkrst.I2C1_CTRL0, .{
            .REG_I2C1_CLK_SRC_SEL = fields.source,
            .REG_I2C1_CLK_DIV_NUM = fields.integral,
            .REG_I2C1_CLK_DIV_NUMERATOR = fields.numerator,
            .REG_I2C1_CLK_DIV_DENOMINATOR = fields.denominator,
        }),
    }
}

fn read_clock(instance: Instance) ClockFields {
    const clkrst = peripherals.HP_SYS_CLKRST;
    return switch (instance) {
        .i2c0 => blk: {
            const word = clkrst.I2C0_CTRL0.read();
            break :blk .{ .source = word.REG_I2C0_CLK_SRC_SEL, .integral = word.REG_I2C0_CLK_DIV_NUM, .numerator = word.REG_I2C0_CLK_DIV_NUMERATOR, .denominator = word.REG_I2C0_CLK_DIV_DENOMINATOR };
        },
        .i2c1 => blk: {
            const word = clkrst.I2C1_CTRL0.read();
            break :blk .{ .source = word.REG_I2C1_CLK_SRC_SEL, .integral = word.REG_I2C1_CLK_DIV_NUM, .numerator = word.REG_I2C1_CLK_DIV_NUMERATOR, .denominator = word.REG_I2C1_CLK_DIV_DENOMINATOR };
        },
    };
}

/// Last generation's hardware evidence, captured before W1C. `raw`
/// accumulates master events; `status` is SR at the last record.
pub const Diagnostics = struct {
    raw: u32 = 0,
    status: u32 = 0,
    /// COMMANDn_DONE bits of the last loaded list.
    commands_done: u8 = 0,
    segments: u32 = 0,
    /// RX bytes the FIFO lacked when a segment was drained.
    rx_shortfall: u8 = 0,
    fsm_resets: u8 = 0,
    completion: ?Completion = null,
};

/// Stationary caller storage for one HP I2C controller in master mode.
/// Use on a single-controller bus.
pub const Bus = struct {
    instance: Instance = .i2c0,
    lease: clocks.PeripheralLease = .{},
    machine: logic.Machine = .{},
    frequency: u32 = 0,
    previous_clock: ClockFields = undefined,
    sda: ?Pin = null,
    scl: ?Pin = null,
    writes: []const []const u8 = &.{},
    tx_cursor: logic.VectorCursor([]const u8, logic.fifo_bytes) = .{},
    rx_cursor: logic.VectorCursor([]u8, logic.fifo_bytes) = .{},
    reads: []const []u8 = &.{},
    diagnostic: Diagnostics = .{},
    blocking_generation: ?u64 = null,
    /// A generation a blocking alias gave up on without consuming it.
    abandoned: ?u64 = null,
    recovering: bool = false,

    fn owned(self: *Bus) BusError!void {
        if (owners[@backingInt(self.instance)] != self) return error.Unavailable;
        if (self.recovering) return error.Busy;
    }

    fn timing_for(frequency: u32) BusError!logic.Timing {
        const rates = try clocks.read_frequencies();
        return logic.calculate_timing(clocks.xtal_hz, rates.apb, frequency);
    }

    /// i2c_hal_master_init (i2c_hal.c:39-50), the H2-model bus timing in
    /// the i2c_ll_master_set_bus_timing encoding, the SCL filter, every
    /// event masked and cleared, FIFO mode, then CONF_UPGATE.
    fn program(self: *Bus, timing: logic.Timing) void {
        const r = regs(self.instance);
        set_clock(self.instance, .{ .source = 0, .integral = timing.divider, .numerator = 0, .denominator = 0 });
        r.INT_ENA.write_raw(0);
        r.INT_CLR.write_raw(logic.events.all);
        r.CTR.modify(.{
            .MS_MODE = 1,
            .SDA_FORCE_OUT = 0,
            .SCL_FORCE_OUT = 0,
            .ARBITRATION_EN = 0,
            .RX_FULL_ACK_LEVEL = 0,
            .TX_LSB_FIRST = 0,
            .RX_LSB_FIRST = 0,
        });
        r.FIFO_CONF.modify(.{ .NONFIFO_EN = 0 });
        r.FILTER_CFG.write(.{
            .SCL_FILTER_THRES = timing.scl_filter,
            .SDA_FILTER_THRES = timing.scl_filter,
            .SCL_FILTER_EN = @intFromBool(timing.scl_filter != 0),
            .SDA_FILTER_EN = @intFromBool(timing.scl_filter != 0),
        });
        r.SCL_LOW_PERIOD.write(.{ .SCL_LOW_PERIOD = timing.low });
        r.SCL_HIGH_PERIOD.write(.{ .SCL_HIGH_PERIOD = timing.high, .SCL_WAIT_HIGH_PERIOD = timing.wait_high });
        r.SDA_HOLD.write(.{ .TIME = timing.sda_hold });
        r.SDA_SAMPLE.write(.{ .TIME = timing.sda_sample });
        r.SCL_RSTART_SETUP.write(.{ .TIME = timing.setup });
        r.SCL_STOP_SETUP.write(.{ .TIME = timing.setup });
        r.SCL_START_HOLD.write(.{ .TIME = timing.setup });
        r.SCL_STOP_HOLD.write(.{ .TIME = timing.setup });
        r.TO.write(.{ .TIME_OUT_VALUE = logic.timeout_value(timing), .TIME_OUT_EN = 1 });
        reset_fifos(r);
        r.CTR.modify(.{ .CONF_UPGATE = 1 });
    }

    fn reset_fifos(r: *volatile Regs) void {
        r.FIFO_CONF.modify(.{ .TX_FIFO_RST = 1, .RX_FIFO_RST = 1 });
        r.FIFO_CONF.modify(.{ .TX_FIFO_RST = 0, .RX_FIFO_RST = 0 });
    }

    /// Claim `instance`: clock lease (XTAL function clock), exclusive
    /// controller reset, source XTAL with the integer divider of `config`.
    pub fn claim(self: *Bus, instance: Instance, config: Config) BusError!void {
        guard.require_primary();
        if (irq.current_level() != 0) return error.Busy;
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        if (owners[@backingInt(instance)] != null) return error.Busy;
        if (self.machine.phase != .off) return error.Busy;
        const peripheral: clocks.Peripheral = switch (instance) {
            .i2c0 => .i2c0,
            .i2c1 => .i2c1,
        };
        // The lease freezes the clock tree, so APB read here stays valid.
        try self.lease.claim(peripheral, .xtal);
        errdefer self.lease.deinit() catch {};
        const timing = try timing_for(config.frequency);
        try self.lease.reset();
        self.instance = instance;
        self.machine = .{};
        try self.machine.claim();
        self.frequency = config.frequency;
        self.sda = null;
        self.scl = null;
        self.writes = &.{};
        self.reads = &.{};
        self.diagnostic = .{};
        self.abandoned = null;
        self.previous_clock = read_clock(instance);
        self.program(timing);
        owners[@backingInt(instance)] = self;
    }

    /// Change the bus rate; configure family.
    pub fn configure(self: *Bus, config: Config) BusError!void {
        guard.require_primary();
        if (irq.current_level() != 0) return error.Busy;
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        try self.owned();
        self.record_locked(.untimed);
        try self.machine.configure();
        const timing = try timing_for(config.frequency);
        self.frequency = config.frequency;
        self.program(timing);
    }

    /// Route SDA and SCL as open-drain pads with pull-ups, output and input
    /// through the matrix (i2c_common.c pin setup; Matrix 68–71).
    /// Configure family; the pads stay with the caller after deinit.
    pub fn connect_pins(self: *Bus, sda: Pin, scl: Pin) BusError!void {
        guard.require_primary();
        if (irq.current_level() != 0) return error.Busy;
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        try self.owned();
        self.record_locked(.untimed);
        try self.machine.configure();
        const pads = [_]Pin{ sda, scl };
        const outputs = switch (self.instance) {
            .i2c0 => [_]microzig.hal.gpio.OutputSignal{ signals.output.i2c0_sda_pad_out, signals.output.i2c0_scl_pad_out },
            .i2c1 => [_]microzig.hal.gpio.OutputSignal{ signals.output.i2c1_sda_pad_out, signals.output.i2c1_scl_pad_out },
        };
        const inputs = switch (self.instance) {
            .i2c0 => [_]microzig.hal.gpio.InputSignal{ signals.input.i2c0_sda_pad_in, signals.input.i2c0_scl_pad_in },
            .i2c1 => [_]microzig.hal.gpio.InputSignal{ signals.input.i2c1_sda_pad_in, signals.input.i2c1_scl_pad_in },
        };
        for (pads, outputs, inputs) |pad, output, input| {
            pad.put(1);
            pad.apply(.{ .output_enable = true, .input_enable = true, .open_drain = true, .pull = .up });
            pad.connect_peripheral_to_output(.{ .signal = output });
            pad.connect_input_to_peripheral(.{ .signal = input });
        }
        self.sda = sda;
        self.scl = scl;
    }

    /// Submit one transaction: `writes` in order, then `reads` after a
    /// repeated START. No writes and no reads is an address-only probe.
    /// The slices stay borrowed until the terminal completion is polled.
    pub fn transaction(self: *Bus, address: Address, writes: []const []const u8, reads: []const []u8) BusError!u64 {
        guard.require_primary();
        if (irq.current_level() != 0) return error.Busy;
        {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            try self.owned();
            self.record_locked(.untimed);
            try self.machine.configure();
        }
        const tx_total = try logic.admitted_total(writes);
        const rx_total = try logic.admitted_total(reads);
        return self.submit(address, writes, reads, tx_total, rx_total, null);
    }

    fn submit(self: *Bus, address: Address, writes: []const []const u8, reads: []const []u8, tx_total: usize, rx_total: usize, budget: ?*const Budget) BusError!u64 {
        // Prepare the first write list in foreground; subsequent lists use
        // resumable preparation under the service mask.
        var tx_cursor: @TypeOf(self.tx_cursor) = .{};
        while (!tx_cursor.prepare(writes, @min(tx_total, logic.chunk_bytes))) {}
        var rx_cursor: @TypeOf(self.rx_cursor) = .{};
        const first_read = if (tx_total == 0) @min(rx_total, logic.chunk_bytes) else 0;
        while (!rx_cursor.prepare(reads, first_read)) {}
        const expired = if (budget) |limit| deadline_expired(limit) else false;
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        try self.owned();
        self.record_locked(.untimed);
        try self.machine.check_submit(@backingInt(address), rx_total, expired);
        const generation = try self.machine.start(@backingInt(address), tx_total, rx_total);
        if (budget != null) self.blocking_generation = generation;
        self.tx_cursor = tx_cursor;
        self.rx_cursor = rx_cursor;
        self.writes = if (tx_total == 0) &.{} else writes;
        self.reads = if (rx_total == 0) &.{} else reads;
        self.diagnostic = .{};
        regs(self.instance).INT_CLR.write_raw(logic.events.all);
        self.load(self.machine.segment, .first);
        return generation;
    }

    /// Load a command list and its TX bytes, then trigger it if allowed.
    fn load(self: *Bus, segment: logic.Segment, kind: ListKind) void {
        const r = regs(self.instance);
        reset_fifos(r);
        if (segment.address) |byte| r.DATA.write_raw(byte);
        var bytes: [logic.fifo_bytes]u8 = undefined;
        const data = bytes[0..segment.write_len];
        self.tx_cursor.copy(data);
        for (data) |byte| r.DATA.write_raw(byte);
        inline for (0..logic.command_count) |index| {
            @field(r, std.fmt.comptimePrint("COMD{d}", .{index})).write_raw(if (index < segment.count) segment.commands[index] else 0);
        }
        // i2c_hal_master_trans_start (i2c_hal.c:98-102).
        r.CTR.modify(.{ .CONF_UPGATE = 1 });
        // END holds SCL low. A timeout may have released it since the
        // snapshot (TRM §§26.4.9–26.4.10). Leave the error for service.
        if (kind == .continuation and !self.machine.confirm_continuation(r.INT_RAW.raw)) return;
        r.CTR.modify(.{ .TRANS_START = 1 });
        self.diagnostic.segments +|= 1;
    }

    fn commands_done(r: *volatile Regs) u8 {
        var mask: u8 = 0;
        inline for (0..logic.command_count) |index| {
            if (@field(r, std.fmt.comptimePrint("COMD{d}", .{index})).raw & (1 << 31) != 0) mask |= 1 << index;
        }
        return mask;
    }

    /// Record and acknowledge master events and act on the result. Caller
    /// holds the critical section.
    fn record_locked(self: *Bus, launch: Launch) void {
        const r = regs(self.instance);
        const raw = r.INT_RAW.raw & logic.events.master;
        const sr = r.SR.raw;
        const phase = self.machine.phase;
        const live = phase == .active or phase == .draining or phase == .stopping;
        if (!live) {
            // Stale events are acknowledged without a result.
            if (raw != 0) r.INT_CLR.write_raw(raw);
            return;
        }
        const bus_status: @TypeOf(r.SR.read()) = @bitCast(sr);
        const clearing = r.SCL_SP_CONF.read().SCL_RST_SLV_EN != 0;
        // RXFIFO_CNT is the received byte count (TRM v0.2 Register 26.18).
        const done = if (raw != 0) commands_done(r) else 0;
        var next = self.machine;
        const step = next.record(logic.Snapshot.decode(raw, bus_status.BUS_BUSY != 0 or clearing, bus_status.RXFIFO_CNT, done));

        if (raw != 0) {
            self.diagnostic.raw |= raw;
            self.diagnostic.commands_done = done;
            r.INT_CLR.write_raw(raw);
        }
        self.diagnostic.status = sr;
        self.diagnostic.rx_shortfall += step.shortfall;
        if (step.drain != 0) {
            var bytes: [logic.fifo_bytes]u8 = undefined;
            for (bytes[0..step.drain]) |*byte| byte.* = r.DATA.read().FIFO_RDATA;
            self.rx_cursor.copy(bytes[0..step.drain]);
        }
        self.machine = next;
        if (step.action == .reset_fsm) self.reset_fsm();

        if (launch == .expired or (launch == .untimed and self.blocking_generation != null)) return;
        switch (next.continue_at_end()) {
            .none => return,
            .load => {
                if (!self.tx_cursor.prepare(self.writes, next.segment.write_len)) return;
                if (!self.rx_cursor.prepare(self.reads, next.segment.read_len)) return;
            },
            .send_stop => {},
            .reset_fsm => unreachable,
        }
        self.machine = next;
        self.load(self.machine.segment, .continuation);
    }

    /// FSM reset, then nine hardware SCL pulses (i2c_ll.h:782-820;
    /// i2c_master.c:110-150 with I2C_LL_SUPPORT_HW_FSM_RST/CLR_BUS).
    fn reset_fsm(self: *Bus) void {
        const r = regs(self.instance);
        r.CTR.modify(.{ .FSM_RST = 1 });
        reset_fifos(r);
        r.SCL_SP_CONF.modify(.{ .SCL_RST_SLV_NUM = 9, .SCL_RST_SLV_EN = 1 });
        r.CTR.modify(.{ .CONF_UPGATE = 1 });
        self.diagnostic.fsm_resets +|= 1;
    }

    /// Non-consuming snapshot; does not acknowledge or service hardware.
    pub fn diagnostics(self: *Bus) BusError!Diagnostics {
        guard.require_primary();
        _ = irq.current_level();
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        try self.owned();
        var snapshot = self.diagnostic;
        if (snapshot.raw == 0) snapshot.raw = regs(self.instance).INT_RAW.raw;
        snapshot.status = regs(self.instance).SR.raw;
        if (self.machine.terminal) |completion| snapshot.completion = completion;
        return snapshot;
    }

    fn service(self: *Bus) BusError!void {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        try self.owned();
        self.record_locked(.untimed);
    }

    pub fn status(self: *Bus) BusError!Phase {
        guard.require_primary();
        _ = irq.current_level();
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        try self.service();
        return self.machine.phase;
    }

    pub fn poll(self: *Bus) BusError!?Completion {
        guard.require_primary();
        _ = irq.current_level();
        return self.poll_generation(null, .untimed);
    }

    fn poll_generation(self: *Bus, generation: ?u64, launch: Launch) BusError!?Completion {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        try self.owned();
        if (self.blocking_generation) |reserved| {
            if (generation != reserved) return error.Busy;
        }
        self.record_locked(launch);
        if (self.machine.phase == .fault) return null;
        if (generation) |expected| {
            const pending = self.machine.terminal orelse return null;
            if (pending.generation != expected) return null;
        }
        const completion = self.machine.poll();
        if (completion) |value| {
            self.diagnostic.completion = value;
            self.writes = &.{};
            self.reads = &.{};
        }
        return completion;
    }

    /// Request a stop. A running command list is not cut: STOP follows its
    /// END, its own STOP ends it, or an error stops it.
    pub fn cancel(self: *Bus) BusError!void {
        guard.require_primary();
        _ = irq.current_level();
        return self.cancel_locked(.untimed);
    }

    fn cancel_locked(self: *Bus, launch: Launch) BusError!void {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        try self.owned();
        self.machine.inhibit_load = true;
        defer self.machine.inhibit_load = false;
        // A boundary, completion or error may have latched since the last
        // service. Reconcile it before cancellation assigns an outcome.
        self.record_locked(launch);
        try self.machine.cancel();
        self.record_locked(launch);
    }

    pub fn stop(self: *Bus, timeout_us: u32, poll_limit: u32) BusError!void {
        guard.require_primary();
        if (irq.current_level() != 0) return error.Busy;
        const generation = blk: {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            try self.owned();
            if (self.machine.phase == .fault) return error.Failed;
            break :blk self.machine.generation;
        };
        var budget = Budget.init(tick() catch 0, timeout_us, poll_limit, microzig.hal.systimer.ticks_per_us()) catch return error.InvalidDeadline;
        try self.cancel_locked(if (deadline_expired(&budget)) .expired else .allowed);
        while (true) {
            const launch: Launch = if (deadline_expired(&budget)) .expired else .allowed;
            const phase = blk: {
                const cs = microzig.interrupt.enter_critical_section();
                defer cs.leave();
                try self.owned();
                if (self.machine.generation != generation) return error.Unavailable;
                self.record_locked(launch);
                break :blk self.machine.phase;
            };
            const stop_now = tick() catch budget.start +% budget.ticks;
            if (phase == .ready) {
                if (budget.expired(stop_now)) return error.Failed;
                return;
            }
            if (phase == .fault) return error.Failed;
            const now = tick() catch budget.start +% budget.ticks;
            if (budget.expired(now)) {
                const cs = microzig.interrupt.enter_critical_section();
                defer cs.leave();
                try self.owned();
                if (self.machine.generation != generation) return error.Unavailable;
                // An ISR may have completed and consumed this generation
                // while the deadline clock was sampled. Reconcile before
                // deciding that the stop failed.
                self.record_locked(.expired);
                self.machine.failed_stop();
                return error.Failed;
            }
        }
    }

    /// Wire time of `bits` SCL periods, in microseconds, at least 1.
    fn bits_us(self: *const Bus, bits: u32) u32 {
        return @intCast(@max(1, (@as(u64, bits) * 1_000_000 + self.frequency - 1) / self.frequency));
    }

    /// Exclusive controller reset, configuration again and nine SCL
    /// pulses. Idle proof: with pins connected both pads read high, else
    /// BUS_BUSY reads 0. A reset alone never proves a wedged external bus
    /// recovered; on failed proof the bus stays in fault.
    pub fn recover(self: *Bus) BusError!void {
        guard.require_primary();
        if (irq.current_level() != 0) return error.Busy;
        var timing: logic.Timing = undefined;
        {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            try self.owned();
            switch (self.machine.phase) {
                .active, .draining, .stopping => return error.Busy,
                .ready => if (self.machine.terminal != null) return error.Busy,
                .off, .fault => {},
            }
            timing = try timing_for(self.frequency);
            self.recovering = true;
        }
        defer {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            self.recovering = false;
        }
        var budget = Budget.init(tick() catch 0, 2 * self.bits_us(9) + 100, 1_000_000, microzig.hal.systimer.ticks_per_us()) catch return error.InvalidDeadline;
        {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            try self.lease.check_reset();
            // Reset and every subsequent failure require a new idle proof.
            self.machine.phase = .fault;
            try self.lease.reset();
            self.program(timing);
            self.reset_fsm();
        }
        // Nine pulses take nine SCL periods; allow twice that plus 100 us.
        const r = regs(self.instance);
        // esp32-s31-peripherals.md invariant 8: a self-clearing handshake
        // observed clear is accepted even after the deadline.
        while (r.SCL_SP_CONF.read().SCL_RST_SLV_EN != 0) {
            const now = tick() catch budget.start +% budget.ticks;
            if (budget.expired(now)) {
                const cs = microzig.interrupt.enter_critical_section();
                defer cs.leave();
                r.SCL_SP_CONF.modify(.{ .SCL_RST_SLV_EN = 0 });
                r.CTR.modify(.{ .CONF_UPGATE = 1 });
                return error.Failed;
            }
        }
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        r.CTR.modify(.{ .CONF_UPGATE = 1 });
        r.INT_CLR.write_raw(logic.events.all);
        const idle = if (self.sda != null and self.scl != null)
            self.sda.?.read() == 1 and self.scl.?.read() == 1
        else
            r.SR.read().BUS_BUSY == 0;
        if (!idle) return error.Failed;
        try self.machine.recover(true);
    }

    /// Release the controller; idempotent. Pads stay with the caller.
    pub fn deinit(self: *Bus) BusError!void {
        guard.require_primary();
        _ = irq.current_level();
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        if (owners[@backingInt(self.instance)] != self) return;
        if (self.recovering) return error.Busy;
        self.record_locked(.untimed);
        try self.machine.deinit();
        const r = regs(self.instance);
        r.INT_ENA.write_raw(0);
        r.INT_CLR.write_raw(logic.events.all);
        owners[@backingInt(self.instance)] = null;
        set_clock(self.instance, self.previous_clock);
        self.sda = null;
        self.scl = null;
        try self.lease.deinit();
    }

    /// Handle for the portable adapters (`hal.drivers.I2C_Device`,
    /// `I2C_DatagramDevice`). Every alias drives this bus's machine.
    pub fn handle(self: *Bus) I2C {
        guard.require_primary();
        _ = irq.current_level();
        return .{ .bus = self };
    }

    /// Discard only the abandoned generation, if recovery published it.
    fn discard_abandoned(self: *Bus) BusError!void {
        const generation = self.abandoned orelse return;
        _ = try self.poll_generation(generation, .untimed);
        self.abandoned = null;
    }

    fn release_blocking(self: *Bus) void {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        self.blocking_generation = null;
    }

    fn blocking(self: *Bus, address: Address, writes: []const []const u8, reads: []const []u8, timeout: ?Duration, read_only: bool) Error!void {
        if (irq.current_level() != 0) return error.UnknownAbort;
        const tx_total = logic.admitted_total(writes) catch return error.UnknownAbort;
        const rx_total = logic.admitted_total(reads) catch return error.UnknownAbort;
        if (read_only and rx_total == 0) return;
        const timeout_us: u32 = if (timeout) |value|
            std.math.cast(u32, value.to_us()) orelse return error.UnknownAbort
        else
            default_timeout_us;
        // About 400 polls per microsecond of deadline: the SYSTIMER
        // deadline, not the backstop, ends a live transaction.
        const polls = std.math.cast(u32, @as(u64, timeout_us) * 400) orelse std.math.maxInt(u32);
        var budget = Budget.init(tick() catch 0, timeout_us, polls, microzig.hal.systimer.ticks_per_us()) catch return error.UnknownAbort;
        // As i2c_master.c:682 does after a timeout: reset before the next transaction.
        if ((self.status() catch return error.UnknownAbort) == .fault)
            self.recover() catch return error.Timeout;
        self.discard_abandoned() catch return error.UnknownAbort;
        const generation = self.submit(address, writes, reads, tx_total, rx_total, &budget) catch |err| return switch (err) {
            error.TargetAddressReserved => error.TargetAddressReserved,
            error.StartExpired => error.Timeout,
            else => error.UnknownAbort,
        };
        defer self.release_blocking();
        const completion = while (true) {
            const launch: Launch = if (deadline_expired(&budget)) .expired else .allowed;
            const observed = self.poll_generation(generation, launch) catch return error.UnknownAbort;
            const now = tick() catch budget.start +% budget.ticks;
            if (budget.expired(now)) {
                if (observed == null) {
                    // Up to one segment (34 bytes of nine bits) may still run.
                    self.stop(4 * self.bits_us(34 * 9) + 1000, polls) catch {
                        if ((self.poll_generation(generation, .untimed) catch null) != null) return error.Timeout;
                        self.recover() catch {
                            self.abandoned = generation;
                            return error.Timeout;
                        };
                    };
                    if ((self.poll_generation(generation, .untimed) catch null) == null) self.abandoned = generation;
                }
                return error.Timeout;
            }
            if (observed) |value| break value;
        };
        return switch (completion.outcome) {
            .done => {},
            .execution_incomplete => error.ExecutionIncomplete,
            .nack => error.NoAcknowledge,
            .arbitration_lost => error.ArbitrationLost,
            .timeout => error.Timeout,
            .stopped => error.UnknownAbort,
        };
    }
};

/// Portable handle: the blocking and vectored aliases of hal.i2c.I2C.
/// `Busy`, `Unavailable` and `Failed` admission results map to
/// `UnknownAbort`, the portable set's only general error; a null timeout
/// waits `default_timeout_us`.
/// Use on a single-controller bus.
pub const I2C = struct {
    bus: *Bus,

    pub fn write_blocking(self: I2C, address: Address, data: []const u8, timeout: ?Duration) Error!void {
        guard.require_primary();
        if (irq.current_level() != 0) return error.UnknownAbort;
        return self.bus.blocking(address, &.{data}, &.{}, timeout, false);
    }

    pub fn writev_blocking(self: I2C, address: Address, chunks: []const []const u8, timeout: ?Duration) Error!void {
        guard.require_primary();
        if (irq.current_level() != 0) return error.UnknownAbort;
        return self.bus.blocking(address, chunks, &.{}, timeout, false);
    }

    /// A zero-length read sends nothing, as hal.i2c on C3/C6/H2.
    pub fn read_blocking(self: I2C, address: Address, dst: []u8, timeout: ?Duration) Error!void {
        guard.require_primary();
        if (irq.current_level() != 0) return error.UnknownAbort;
        return self.readv_blocking(address, &.{dst}, timeout);
    }

    pub fn readv_blocking(self: I2C, address: Address, chunks: []const []u8, timeout: ?Duration) Error!void {
        guard.require_primary();
        if (irq.current_level() != 0) return error.UnknownAbort;
        return self.bus.blocking(address, &.{}, chunks, timeout, true);
    }

    pub fn write_then_read_blocking(self: I2C, address: Address, src: []const u8, dst: []u8, timeout: ?Duration) Error!void {
        guard.require_primary();
        if (irq.current_level() != 0) return error.UnknownAbort;
        return self.bus.blocking(address, &.{src}, &.{dst}, timeout, false);
    }

    pub fn writev_then_readv_blocking(self: I2C, address: Address, write_chunks: []const []const u8, read_chunks: []const []u8, timeout: ?Duration) Error!void {
        guard.require_primary();
        if (irq.current_level() != 0) return error.UnknownAbort;
        return self.bus.blocking(address, write_chunks, read_chunks, timeout, false);
    }
};
