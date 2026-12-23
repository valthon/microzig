//! ESP32-S31 classical CAN, polling TX buffer 1 and the RX FIFO.
//! Register layout: ESP-IDF v6.1.1 soc/esp32s31/register/soc/twaifd_struct.h.
const std = @import("std");
const microzig = @import("microzig");
const common = @import("../twai.zig");
const logic = @import("s31.zig");
const gpio = @import("../gpio/esp32_s31.zig");
const hal = microzig.hal;
const p = microzig.chip.peripherals;
const clocks = hal.clocks;
const systimer = hal.systimer;
const Deadline = microzig.drivers.time.Deadline;
const Budget = @import("../gdma/s31.zig").Budget;

pub const controller_count = 2;
pub const Bitrate = common.Bitrate;
pub const Identifier = common.Identifier;
pub const Frame = common.Frame;
pub const Mode = common.Mode;
pub const Timing = logic.Timing;
pub const Filter = logic.Filter;
pub const Config = struct {
    timing: Timing,
    mode: Mode = .normal,
    filter: Filter = .accept_all,
    tx: hal.gpio.Pin,
    rx: hal.gpio.Pin,
};
pub const Error = clocks.LeaseError || common.Error || error{
    InvalidConfig,
    InvalidDeadline,
    ClockUpdateTimeout,
    UnsupportedRate,
    Pending,
    TxFailed,
    Aborted,
    Failed,
    TransmitPending,
    AlignmentLost,
    CleanupFailed,
};
pub const ErrorCounters = struct { tx: u9, rx: u9, bus_off: bool };
pub const Controller = Instance(0).Controller;

const Phase = enum { off, running, bus_off, recovering, stopped, fault };
const Pins = logic.Pins;
var claims: [controller_count]?logic.Claim = @splat(null);

const mux: *volatile [gpio.pin_count]@TypeOf(p.IO_MUX.GPIO0) = @ptrCast(&p.IO_MUX.GPIO0);
const pin_regs: *volatile [gpio.pin_count]@TypeOf(p.GPIO.PIN0) = @ptrCast(&p.GPIO.PIN0);

const Pad = struct {
    pin: u6,
    iomux: u32,
    routing: u32,
    latch: u1,
    oe: bool,
    open_drain: u1,
    lp_mux: u1,

    fn save(pin: u6) Pad {
        const bank = pin >= 32;
        const shift: u5 = @truncate(pin);
        return .{
            .pin = pin,
            .iomux = mux[pin].raw,
            .routing = gpio.get_output_routing(pin),
            .latch = @truncate((if (bank) p.GPIO.OUT1.raw else p.GPIO.OUT.raw) >> shift),
            .oe = (if (bank) p.GPIO.ENABLE1.raw else p.GPIO.ENABLE.raw) & (@as(u32, 1) << shift) != 0,
            .open_drain = pin_regs[pin].read().PAD_DRIVER,
            .lp_mux = if (pin < 8) @truncate(p.LP_SYS.PADCTRL.read().PAD_MUX_SEL >> @as(u3, @intCast(pin))) else 0,
        };
    }

    fn restore(self: Pad) void {
        gpio.put(self.pin, self.latch);
        gpio.set_open_drain(self.pin, self.open_drain != 0);
        mux[self.pin].write_raw(self.iomux);
        if (self.pin < 8) {
            const shift: u3 = @intCast(self.pin);
            const old = p.LP_SYS.PADCTRL.read().PAD_MUX_SEL;
            const mask = @as(u8, 1) << shift;
            p.LP_SYS.PADCTRL.modify_one("PAD_MUX_SEL", (old & ~mask) | (@as(u8, self.lp_mux) << shift));
        }
    }
};

fn check_context() error{Busy}!void {
    @import("../primary_guard.zig").require_primary();
    if (microzig.cpu.interrupt.dispatch_masked()) return error.Busy;
}

fn make_budget(deadline: Deadline) Error!Budget {
    if (!deadline.can_be_reached()) return error.InvalidDeadline;
    var sample: u64 = undefined;
    {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        if (!systimer.Unit.unit0.try_read_extended_masked(null, &sample)) return error.Timeout;
    }
    return logic.budget(sample, deadline.timeout.to_us(), systimer.ticks_per_us());
}

fn fixed_budget() error{Timeout}!Budget {
    const now = try systimer.unit(0).try_read();
    const rate = systimer.ticks_per_us();
    return Budget.init(now, 1000, @intCast(1000 * rate), rate) catch unreachable;
}

fn tick(budget: *Budget) error{Timeout}!void {
    if (budget.expired(try systimer.unit(0).try_read())) return error.Timeout;
}

fn route_output(pin: u6, signal: gpio.OutputSignal) void {
    gpio.set_output_signal(pin, .{
        .signal = @backingInt(signal),
        .invert = false,
        .invert_output_enable_signal = false,
        .output_enable_signal_controlled_by_peripheral = false,
    });
}

pub fn Instance(comptime index: usize) type {
    if (index >= controller_count) @compileError("invalid ESP32-S31 TWAI instance");
    const regs = if (index == 0) p.TWAI0 else p.TWAI1;
    const tx_ram = if (index == 0) p.TWAI0_TX_BUFFER1 else p.TWAI1_TX_BUFFER1;
    const clock = if (index == 0) &p.HP_SYS_CLKRST.TWAI0_CTRL0 else &p.HP_SYS_CLKRST.TWAI1_CTRL0;
    const ram = if (index == 0) &p.HP_SYS.CAN0_MEM_LP_CTRL else &p.HP_SYS.CAN1_MEM_LP_CTRL;
    const clk_sel = if (index == 0) "REG_TWAI0_CLK_SRC_SEL" else "REG_TWAI1_CLK_SRC_SEL";
    const ram_lp = if (index == 0) "CAN0_MEM_LP_EN" else "CAN1_MEM_LP_EN";
    const ram_force = if (index == 0) "CAN0_MEM_FORCE_CTRL" else "CAN1_MEM_FORCE_CTRL";
    const rx_signal = @backingInt(if (index == 0) hal.gpio.signals.input.twai0_rx else hal.gpio.signals.input.twai1_rx);
    const tx_signal = if (index == 0) hal.gpio.signals.output.twai0_tx else hal.gpio.signals.output.twai1_tx;
    const rx_selector = &@field(p.GPIO, std.fmt.comptimePrint("FUNC{d}_IN_SEL_CFG", .{rx_signal}));

    return struct {
        /// Keep the handle stationary and serialize calls. Lend the pads until deinit.
        pub const Controller = struct {
            const Self = @This();

            lease: clocks.PeripheralLease = .{},
            phase: Phase = .off,
            mode: Mode = .normal,
            saved: ?Saved = null,
            routed: bool = false,
            alignment_lost: bool = false,
            tx: ?logic.Tx = null,
            empty_pending: bool = false,

            const Saved = struct {
                tx: Pad,
                rx: ?Pad,
                selector: u32,
                clock_source: u2,
                ram_lp_enabled: u1,
                ram_forced: u1,
            };
            pub fn init(self: *Self, config: Config, deadline: Deadline) Error!void {
                try check_context();
                if (claims[index] != null or self.phase != .off) return error.Busy;
                const pins: Pins = .{ .tx = @backingInt(config.tx), .rx = @backingInt(config.rx) };
                if ((pins.tx == pins.rx) != (config.mode == .self_test) or !config.timing.valid()) return error.InvalidConfig;
                const filter = try config.filter.words();
                var budget = self.begin_setup(pins, config, deadline) catch |err| {
                    if (self.owns()) try self.unwind_init();
                    return err;
                };
                self.finish_setup(pins, config, filter, &budget) catch |err| {
                    try self.unwind_init();
                    return err;
                };
                self.phase = .running;
            }

            fn begin_setup(self: *Self, pins: Pins, config: Config, deadline: Deadline) Error!Budget {
                const cs = microzig.interrupt.enter_critical_section();
                defer cs.leave();
                for ([_]u6{ pins.tx, pins.rx }) |pin| {
                    if (!gpio.is_bonded(pin) or gpio.usb_conflict(pin) != null) return error.InvalidConfig;
                }
                try logic.Claim.check(claims, index, pins);
                var budget = try make_budget(deadline);
                try tick(&budget);
                try self.lease.claim(if (index == 0) .twai0 else .twai1, .xtal);
                errdefer if (!self.owns()) self.lease.deinit() catch unreachable;
                try self.lease.check_reset();
                if (config.timing.source_hz != self.lease.rate_hz) return error.UnsupportedRate;
                try self.check_gate();
                const mem = ram.read();
                const saved: Saved = .{
                    .tx = .save(pins.tx),
                    .rx = if (pins.tx != pins.rx) .save(pins.rx) else null,
                    .selector = rx_selector.raw,
                    .clock_source = @field(clock.read(), clk_sel),
                    .ram_lp_enabled = @field(mem, ram_lp),
                    .ram_forced = @field(mem, ram_force),
                };
                try tick(&budget);
                self.saved = saved;
                self.mode = config.mode;
                self.phase = .fault;
                claims[index] = .{ .owner = self, .pins = pins };
                try self.lease.reset();
                return budget;
            }

            fn finish_setup(self: *Self, pins: Pins, config: Config, filter: Filter.Words, budget: *Budget) Error!void {
                {
                    const cs = microzig.interrupt.enter_critical_section();
                    defer cs.leave();
                    try self.check_gate();
                    if (regs.MODE_SETTINGS.read().ENA != 0 or regs.STATUS.read().DOR != 0 or slot_count() == 0)
                        return error.ReadbackFailed;
                    try tick(budget);
                    clock.modify_one(clk_sel, 0);
                    ram.modify_one(ram_lp, 0);
                    ram.modify_one(ram_force, 0);
                    const timing = config.timing;
                    regs.BTR.write(.{ .BRP = timing.brp, .PROP = timing.prop, .PH1 = timing.ph1, .PH2 = timing.ph2, .SJW = timing.sjw });
                    regs.MODE_SETTINGS.write(.{
                        .BMM = @intFromBool(config.mode == .listen_only),
                        .ROM = @intFromBool(config.mode == .listen_only),
                        .STM = @intFromBool(config.mode == .self_test),
                        .ILBP = @intFromBool(config.mode == .self_test),
                        .AFM = 1,
                        .FDE = 0,
                        .TTTM = 0,
                        .RTRLE = 0,
                        .RXBAM = 1,
                        .TBFBO = 1,
                    });
                    regs.FILTER_A_MASK.write(.{ .BIT_MASK_A_VAL = filter.a_mask });
                    regs.FILTER_A_VAL.write(.{ .BIT_VAL_A_VAL = filter.a });
                    regs.FILTER_B_MASK.write(.{ .BIT_MASK_B_VAL = filter.b_mask });
                    regs.FILTER_B_VAL.write(.{ .BIT_VAL_B_VAL = filter.b });
                    regs.FILTER_CONTROL_FILTER_STATUS.write_raw(filter.control);
                    regs.INT_ENA_CLR.write_raw(0xfff);
                    regs.TIMER_INT_ENA.write_raw(0);
                    clear_flags();
                    try tick(budget);
                    self.install_routes(pins);
                    try tick(budget);
                    regs.MODE_SETTINGS.modify_one("ENA", 1);
                }
                while (true) {
                    const bus = sample_bus();
                    try tick(budget);
                    if (bus.enabled and !bus.off) return;
                }
            }

            fn install_routes(self: *Self, pins: Pins) void {
                gpio.set_output_enabled(pins.tx, false);
                if (pins.rx != pins.tx) gpio.set_output_enabled(pins.rx, false);
                gpio.put(pins.tx, 1);
                route_output(pins.tx, .gpio);
                if (pins.rx != pins.tx) route_output(pins.rx, .gpio);
                gpio.set_open_drain(pins.tx, false);
                for ([_]?u6{ pins.tx, if (pins.rx != pins.tx) pins.rx else null }) |maybe_pin| {
                    const pin = maybe_pin orelse continue;
                    gpio.set_mux(pin, .{
                        .pull_down = false,
                        .pull_up = pins.rx == pins.tx,
                        .drive_strength = mux[pin].read().FUN_DRV,
                        .input_enable = pin == pins.rx,
                        .function = 1,
                        .input_filter_enable = false,
                    });
                }
                gpio.set_input_signal(rx_signal, pins.rx, false);
                if (self.mode != .listen_only) route_output(pins.tx, tx_signal);
                gpio.set_output_enabled(pins.tx, true);
                self.routed = true;
            }

            fn owns(self: *const Self) bool {
                const claim = claims[index] orelse return false;
                return claim.owner == @as(*const anyopaque, self);
            }

            fn check_gate(self: *Self) Error!void {
                if (!try self.lease.readback()) return error.ReadbackFailed;
            }

            const Bus = struct { enabled: bool, off: bool };

            fn sample_bus() Bus {
                const enabled = regs.MODE_SETTINGS.read().ENA != 0;
                return .{ .enabled = enabled, .off = enabled and regs.EWL_ERP_FAULT_STATE.read().BOF != 0 };
            }

            fn reconcile(self: *Self) Bus {
                const bus = sample_bus();
                if (bus.off and self.phase == .running) self.phase = .bus_off;
                if (bus.enabled and !bus.off and self.phase == .recovering) self.phase = .running;
                return bus;
            }

            fn entry(self: *Self) Error!void {
                try check_context();
                if (!self.owns()) return error.Unavailable;
                switch (self.phase) {
                    .off => return error.Unavailable,
                    .stopped, .fault => {},
                    .running, .bus_off, .recovering => _ = self.reconcile(),
                }
            }

            fn running(self: *const Self) Error!void {
                switch (self.phase) {
                    .running => {},
                    .bus_off, .recovering => return error.BusOff,
                    .fault => return error.Failed,
                    .off, .stopped => return error.Unavailable,
                }
            }

            fn check_transmit(self: *Self, self_receive: bool) Error!void {
                try self.entry();
                try self.running();
                if (self.mode == .listen_only) return error.ListenOnly;
                if (self.tx != null) return error.Busy;
                if (self_receive != (self.mode == .self_test)) return error.InvalidFrame;
            }

            pub fn start_transmit(self: *Self, frame: Frame, self_receive: bool) Error!void {
                try self.check_transmit(self_receive);
                try self.submit(frame, null);
            }

            pub fn transmit(self: *Self, frame: Frame, self_receive: bool, deadline: Deadline) Error!void {
                try self.check_transmit(self_receive);
                var budget = try make_budget(deadline);
                try self.submit(frame, &budget);
                self.wait(&budget) catch |err| return if (err == error.Timeout) error.TransmitPending else err;
            }

            fn tx_state() logic.TxState {
                return @fromBackingInt(regs.TX_STATUS.read().TXTB0_STATE);
            }

            fn submit(self: *Self, frame: Frame, budget: ?*Budget) Error!void {
                if (self.reconcile().off) return error.BusOff;
                if (budget) |b| try tick(b);
                var state = tx_state();
                if (!self.empty_pending and state.retired()) {
                    regs.TX_COMMAND_TXTB_INFO.write(.{ .TXB1 = 1, .TXCE = 1, .TXT_BUFFER_COUNT = 0 });
                    self.empty_pending = true;
                    state = tx_state();
                }
                if (state != .empty) return error.Busy;
                self.empty_pending = false;

                const words = logic.encode(frame);
                inline for (0..6) |word| {
                    @field(tx_ram, std.fmt.comptimePrint("WORD{d}", .{word})).write_raw(words[word]);
                }
                const baseline = regs.TX_FR_CTR.raw;
                asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
                {
                    const cs = microzig.interrupt.enter_critical_section();
                    defer cs.leave();
                    if (budget) |b| try tick(b);
                    if (self.reconcile().off) return error.BusOff;
                    self.tx = .{ .baseline = baseline };
                    regs.TX_COMMAND_TXTB_INFO.write(.{ .TXB1 = 1, .TXCR = 1, .TXT_BUFFER_COUNT = 0 });
                }
                _ = self.observe();
            }

            fn observe(self: *Self) bool {
                const tx = if (self.tx) |*tx| tx else return false;
                if (tx.terminal != null) return false;
                var state = tx_state();
                const bus = self.reconcile();
                if (bus.off and state.live()) state = tx_state();
                const advanced = state == .failed and bus.off and regs.TX_FR_CTR.raw != tx.baseline;
                const abortable = tx.observe(state, bus.off, advanced);
                if (tx.terminal == .failed) self.phase = .fault;
                return abortable;
            }

            fn pending_entry(self: *Self) Error!void {
                try self.entry();
                if (self.phase == .stopped) return error.Unavailable;
                if (self.phase == .fault and (self.tx == null or self.tx.?.terminal == null)) return error.Failed;
                if (self.tx == null) return error.NotTransmitting;
            }

            fn collect(self: *Self, check: error{Timeout}!void) Error!void {
                const result = try logic.Tx.collect(&self.tx, check);
                return switch (result) {
                    .sent => {},
                    .tx_failed => error.TxFailed,
                    .bus_off => error.BusOff,
                    .aborted => error.Aborted,
                    .failed => error.Failed,
                };
            }

            pub fn poll_transmit(self: *Self) Error!void {
                try self.pending_entry();
                _ = self.observe();
                return self.collect({});
            }

            pub fn wait_transmit(self: *Self, deadline: Deadline) Error!void {
                try self.pending_entry();
                var budget = try make_budget(deadline);
                return self.wait(&budget);
            }

            fn wait(self: *Self, budget: *Budget) Error!void {
                while (true) {
                    const abortable = self.observe();
                    self.collect(tick(budget)) catch |err| switch (err) {
                        error.Pending => {
                            if (self.phase == .bus_off or self.phase == .recovering) self.request_abort(abortable);
                            continue;
                        },
                        error.Timeout => {
                            self.request_abort(abortable);
                            return err;
                        },
                        else => return err,
                    };
                    return;
                }
            }

            pub fn abort_transmit(self: *Self) Error!void {
                try self.pending_entry();
                var budget = try fixed_budget();
                try tick(&budget);
                self.request_abort(self.observe());
            }

            fn request_abort(self: *Self, abortable: bool) void {
                const tx = &self.tx.?;
                if (!abortable or tx.abort_requested) return;
                regs.TX_COMMAND_TXTB_INFO.write(.{ .TXB1 = 1, .TXCA = 1, .TXT_BUFFER_COUNT = 0 });
                tx.abort_requested = true;
            }

            pub fn receive(self: *Self, deadline: Deadline) Error!Frame {
                try self.entry();
                try self.running();
                var budget: ?Budget = null;
                const format: logic.Format = while (true) {
                    if (self.reconcile().off) return error.BusOff;
                    const status = regs.RX_STATUS_RX_SETTINGS.read();
                    if (self.alignment_lost or status.RXMOF != 0) return self.lose_alignment();
                    if (regs.STATUS.read().DOR != 0) return error.Overrun;
                    if (budget == null) budget = try make_budget(deadline);
                    const cs = microzig.interrupt.enter_critical_section();
                    defer cs.leave();
                    try tick(&budget.?);
                    if (status.RXFRC != 0) break @bitCast(regs.RX_DATA.raw);
                };
                const count = format.following_words() catch return self.lose_alignment();
                var id: u32 = 0;
                var data: [2]u32 = @splat(0);
                for (0..count) |word| {
                    if (regs.RX_STATUS_RX_SETTINGS.read().RXMOF == 0) return self.lose_alignment();
                    const value = regs.RX_DATA.raw;
                    switch (word) {
                        0 => id = value,
                        3, 4 => data[word - 3] = value,
                        else => {},
                    }
                }
                if (regs.RX_STATUS_RX_SETTINGS.read().RXMOF != 0) return self.lose_alignment();
                const overrun = regs.STATUS.read().DOR != 0;
                const bus = self.reconcile();
                if (overrun) return error.Overrun;
                const frame = try logic.decode(format, id, data);
                if (bus.off) return error.BusOff;
                return frame;
            }

            fn lose_alignment(self: *Self) error{AlignmentLost} {
                self.alignment_lost = true;
                return error.AlignmentLost;
            }

            pub fn clear_receive(self: *Self) Error!void {
                try self.entry();
                try self.running();
                regs.COMMAND.write(.{ .RRB = 1 });
                _ = regs.RX_STATUS_RX_SETTINGS.read();
                self.alignment_lost = false;
            }

            pub fn error_counters(self: *Self) Error!ErrorCounters {
                try self.entry();
                switch (self.phase) {
                    .off, .stopped => return error.Unavailable,
                    .fault => return error.Failed,
                    else => {},
                }
                const counters = regs.REC_TEC.read();
                return .{ .tx = counters.TEC_VAL, .rx = counters.REC_VAL, .bus_off = self.reconcile().off };
            }

            pub fn recover(self: *Self, deadline: Deadline) Error!void {
                try self.entry();
                switch (self.phase) {
                    .running => return,
                    .off, .stopped => return error.Unavailable,
                    .fault => return error.Failed,
                    .bus_off, .recovering => {},
                }
                _ = self.observe();
                if (self.tx != null) return error.Busy;
                var budget = try make_budget(deadline);
                {
                    const cs = microzig.interrupt.enter_critical_section();
                    defer cs.leave();
                    try tick(&budget);
                    if (self.phase == .bus_off and self.reconcile().off) {
                        regs.COMMAND.write(.{ .ERCRST = 1 });
                        self.phase = .recovering;
                    }
                }
                while (true) {
                    const bus = sample_bus();
                    try tick(&budget);
                    if (bus.enabled and !bus.off) {
                        self.phase = .running;
                        return;
                    }
                }
            }

            pub fn stop(self: *Self, deadline: Deadline) Error!void {
                try self.entry();
                switch (self.phase) {
                    .off => return error.Unavailable,
                    .stopped => return,
                    .fault => return error.Failed,
                    else => {},
                }
                _ = self.observe();
                if (self.tx != null) return error.Busy;
                var budget = try make_budget(deadline);
                {
                    const cs = microzig.interrupt.enter_critical_section();
                    defer cs.leave();
                    try self.lease.check_reset();
                    try tick(&budget);
                    self.phase = .fault;
                }
                try self.cleanup();
                self.phase = .stopped;
            }

            pub fn deinit(self: *Self, deadline: Deadline) Error!void {
                try check_context();
                if (!self.owns()) return;
                switch (self.phase) {
                    .off => unreachable,
                    .stopped => return self.release(),
                    .running, .bus_off, .recovering => {
                        _ = self.reconcile();
                        return error.Busy;
                    },
                    .fault => {},
                }
                if (self.tx != null) return error.Busy;
                {
                    const cs = microzig.interrupt.enter_critical_section();
                    defer cs.leave();
                    try self.release_preflight();
                }
                var budget = try make_budget(deadline);
                try tick(&budget);
                try self.cleanup();
                try self.release();
            }

            fn unwind_init(self: *Self) Error!void {
                {
                    const cs = microzig.interrupt.enter_critical_section();
                    defer cs.leave();
                    try self.release_preflight();
                }
                try self.cleanup();
                try self.release();
            }

            fn release_preflight(self: *Self) Error!void {
                const saved = self.saved orelse return error.Unavailable;
                try logic.Claim.verify(claims[index], self, .{
                    .tx = saved.tx.pin,
                    .rx = if (saved.rx) |rx| rx.pin else saved.tx.pin,
                });
                try self.lease.check_reset();
                try self.check_gate();
            }

            fn cleanup(self: *Self) error{CleanupFailed}!void {
                self.disable_attempt() catch {
                    self.reset_attempt() catch return error.CleanupFailed;
                };
                self.alignment_lost = false;
                self.empty_pending = false;
            }

            fn disable_attempt(self: *Self) Error!void {
                var budget = try fixed_budget();
                try self.disable_and_prove(&budget);
            }

            fn reset_attempt(self: *Self) Error!void {
                var budget = try fixed_budget();
                {
                    const cs = microzig.interrupt.enter_critical_section();
                    defer cs.leave();
                    try self.lease.check_reset();
                    try tick(&budget);
                    self.handoff();
                    try self.lease.reset();
                    try self.check_gate();
                    self.empty_pending = false;
                }
                try self.disable_and_prove(&budget);
            }

            fn disable_and_prove(self: *Self, budget: *Budget) Error!void {
                const cs = microzig.interrupt.enter_critical_section();
                defer cs.leave();
                try self.check_gate();
                if (self.empty_pending and tx_state() != .empty) return error.ReadbackFailed;
                if (regs.MODE_SETTINGS.read().ENA != 0) {
                    try tick(budget);
                    regs.MODE_SETTINGS.modify_one("ENA", 0);
                }
                if (regs.MODE_SETTINGS.read().ENA != 0) return error.ReadbackFailed;
                const count = slot_count();
                if (count == 0 or count > 8) return error.ReadbackFailed;
                const status = regs.TX_STATUS.raw;
                for (0..count) |slot| {
                    const state: u4 = @truncate(status >> @as(u5, @intCast(slot * 4)));
                    if (state != @backingInt(logic.TxState.empty)) return error.ReadbackFailed;
                }
                if (regs.STATUS.read().DOR != 0) {
                    try tick(budget);
                    regs.COMMAND.write(.{ .RRB = 1 });
                }
                const rx = regs.RX_STATUS_RX_SETTINGS.read();
                if (rx.RXFRC != 0 or rx.RXMOF != 0 or rx.RXE == 0 or regs.STATUS.read().DOR != 0)
                    return error.ReadbackFailed;
                try tick(budget);
                clear_flags();
                self.handoff();
            }

            fn handoff(self: *Self) void {
                if (!self.routed) return;
                const pin = self.saved.?.tx.pin;
                gpio.put(pin, 1);
                route_output(pin, .gpio);
                gpio.set_input_constant(rx_signal, 1);
            }

            fn release(self: *Self) Error!void {
                const cs = microzig.interrupt.enter_critical_section();
                defer cs.leave();
                try self.release_preflight();
                const saved = self.saved.?;
                clock.modify_one(clk_sel, saved.clock_source);
                ram.modify_one(ram_lp, saved.ram_lp_enabled);
                ram.modify_one(ram_force, saved.ram_forced);
                if (self.routed) {
                    gpio.set_output_enabled(saved.tx.pin, false);
                    if (saved.rx) |rx| gpio.set_output_enabled(rx.pin, false);
                    rx_selector.write_raw(saved.selector);
                    saved.tx.restore();
                    if (saved.rx) |rx| rx.restore();
                    gpio.set_output_routing(saved.tx.pin, saved.tx.routing);
                    if (saved.rx) |rx| gpio.set_output_routing(rx.pin, rx.routing);
                    gpio.set_output_enabled(saved.tx.pin, saved.tx.oe);
                    if (saved.rx) |rx| gpio.set_output_enabled(rx.pin, rx.oe);
                }
                try self.lease.deinit();
                claims[index] = null;
                self.* = .{};
            }

            fn slot_count() u8 {
                return regs.TX_COMMAND_TXTB_INFO.read().TXT_BUFFER_COUNT;
            }

            fn clear_flags() void {
                // ESP-IDF v6.1.1 esp_hal_twai/esp32s31/include/hal/twaifd_ll.h.
                regs.INT_STAT.write_raw(0xfff);
                regs.TIMER_INT_CLR.write_raw(1);
            }
        };
    };
}
