//! Finite Philips stereo, ESP32-S31 TRM §§27.5–27.8.
const std = @import("std");
const microzig = @import("microzig");
const clocks = @import("../clocks/esp32_s31.zig");
const gdma = @import("../gdma/esp32_s31.zig");
const dma = @import("../gdma/s31.zig");
const gpio_impl = @import("../gpio/esp32_s31.zig");
const guard = @import("../primary_guard.zig");
const logic = @import("s31.zig");
const gpio = microzig.hal.gpio;
const systimer = microzig.hal.systimer;
const p = microzig.chip.peripherals;

pub const SampleBits = @import("../i2s.zig").SampleBits;
pub const Fraction = logic.Fraction;
pub const Config = struct {
    bits: SampleBits = .bits16,
    bck: gpio.Pin,
    ws: gpio.Pin,
    tx_data: ?gpio.Pin = null,
    rx_data: ?gpio.Pin = null,
    clock_divider: u8 = 5,
    bck_divider: u7 = 8,
    fraction: ?Fraction = null,
};
pub const Transfer = struct {
    tx: ?[]const u8 = null,
    rx: ?[]u8 = null,
    tx_descriptor: ?*gdma.Descriptor = null,
    rx_descriptor: ?*gdma.Descriptor = null,
};
pub const Error = gdma.Error || error{ Fault, InvalidConfig, InvalidLength, InvalidPad, Timeout, DmaFault, Underrun, RxFifoFull };

const Phase = enum { off, ready, setup, active, cleanup, fault };
var owners: [2]?*clocks.PeripheralLease = @splat(null);
var pad_loans: gpio_impl.PinMask = 0;

const mux: *volatile [62]@TypeOf(p.IO_MUX.GPIO0) = @ptrCast(&p.IO_MUX.GPIO0);
const pin_regs: *volatile [62]@TypeOf(p.GPIO.PIN0) = @ptrCast(&p.GPIO.PIN0);

fn pad_mask(pin: gpio.Pin) gpio_impl.PinMask {
    return @as(gpio_impl.PinMask, 1) << @backingInt(pin);
}

fn check_pad(pin: gpio.Pin) Error!void {
    const n = @backingInt(pin);
    if (!gpio_impl.is_bonded(n) or gpio_impl.usb_conflict(n) != null) return error.InvalidPad;
    if (n < 8 and p.LP_SYS.PADCTRL.read().PAD_MUX_SEL & (@as(u8, 1) << @as(u3, @intCast(n))) != 0)
        return error.InvalidPad;
    const route: @TypeOf(p.GPIO.FUNC0_OUT_SEL_CFG.read()) = @bitCast(pin.get_output_routing().raw);
    const oe = if (n < 32) p.GPIO.ENABLE.raw else p.GPIO.ENABLE1.raw;
    if (mux[n].read().MCU_SEL != @backingInt(gpio.AlternateFunction.function1) or
        route.FUNC_OE_SEL == 0 or route.FUNC_OE_INV_SEL != 0 or
        oe & (@as(u32, 1) << @as(u5, @truncate(n))) != 0) return error.InvalidPad;
}

const Output = struct {
    pin: gpio.Pin,
    routing: gpio.Pin.OutputRouting,
    open_drain: bool,
    drive: u2,

    fn save(pin: gpio.Pin) Output {
        const n = @backingInt(pin);
        return .{
            .pin = pin,
            .routing = pin.get_output_routing(),
            .open_drain = pin_regs[n].read().PAD_DRIVER != 0,
            .drive = mux[n].read().FUN_DRV,
        };
    }

    fn route(self: Output, signal: gpio.OutputSignal) void {
        self.pin.set_open_drain(false);
        self.pin.set_drive_strength(.@"20mA");
        self.pin.connect_peripheral_to_output(.{ .signal = signal });
    }

    fn restore(self: Output) void {
        self.pin.restore_output_routing(self.routing);
        self.pin.set_open_drain(self.open_drain);
        gpio_impl.set_drive_strength(@backingInt(self.pin), self.drive);
    }
};

fn tick() error{SystimerUnavailable}!u52 {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    return systimer.unit(0).try_read() catch error.SystimerUnavailable;
}

fn check_time(budget: *const dma.Budget, require_iteration: bool) Error!void {
    if (budget.elapsed(try tick()) or (require_iteration and budget.polls == 0)) return error.Timeout;
}

fn begin_poll(budget: *dma.Budget) Error!void {
    try check_time(budget, true);
    budget.polls -= 1;
}

fn validate_buffers(buffers: Transfer) Error!void {
    var regions: [4]dma.Region = undefined;
    var used: usize = 0;
    for ([_]?[]const u8{ buffers.tx, buffers.rx }, [_]?*gdma.Descriptor{ buffers.tx_descriptor, buffers.rx_descriptor }) |data, desc| {
        if (data) |bytes| {
            const descriptor = desc orelse return error.InsufficientDescriptors;
            const payload: dma.Region = .{ .address = @intFromPtr(bytes.ptr), .bytes = bytes.len };
            const storage: dma.Region = .{ .address = @intFromPtr(descriptor), .bytes = @sizeOf(gdma.Descriptor) };
            regions[used..][0..2].* = .{ payload, storage };
            used += 2;
        }
    }
    try logic.validate_regions(regions[0..used]);
}

fn descriptor_control(descriptor: *volatile gdma.Descriptor) u32 {
    asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
    return descriptor.control;
}

pub fn Port(comptime channel: u3) type {
    return Instance(0).Port(channel);
}

pub fn Instance(comptime n: u1) type {
    const name = if (n == 0) "I2S0" else "I2S1";
    const hw = @field(p, name);
    const clock_bank = p.HP_SYS_CLKRST;
    const ctrl = &@field(clock_bank, name ++ "_CTRL0");
    const prefix = "REG_" ++ name ++ "_";
    const ins = gpio.signals.input;
    const outs = gpio.signals.output;
    const sd_in = if (n == 0) ins.i2s0_i_sd_pad_in else ins.i2s1_i_sd_pad_in;
    const sd_out = if (n == 0) outs.i2s0_o_sd_pad_out else outs.i2s1_o_sd_pad_out;
    const tx_bck = if (n == 0) outs.i2s0_o_bck_pad_out else outs.i2s1_o_bck_pad_out;
    const tx_ws = if (n == 0) outs.i2s0_o_ws_pad_out else outs.i2s1_o_ws_pad_out;
    const rx_bck = if (n == 0) outs.i2s0_i_bck_pad_out else outs.i2s1_i_bck_pad_out;
    const rx_ws = if (n == 0) outs.i2s0_i_ws_pad_out else outs.i2s1_i_ws_pad_out;
    const in_sel = &@field(p.GPIO, std.fmt.comptimePrint("FUNC{d}_IN_SEL_CFG", .{@backingInt(sd_in)}));
    const Clock = struct {
        control: u32,
        divider: u32,

        fn control_reg(comptime dir: []const u8) @TypeOf(&@field(clock_bank, name ++ "_" ++ dir ++ "_CTRL0")) {
            return &@field(clock_bank, name ++ "_" ++ dir ++ "_CTRL0");
        }

        fn div_reg(comptime dir: []const u8) @TypeOf(&@field(clock_bank, name ++ "_" ++ dir ++ "_DIV_CTRL0")) {
            return &@field(clock_bank, name ++ "_" ++ dir ++ "_DIV_CTRL0");
        }

        fn save(comptime dir: []const u8) @This() {
            return .{ .control = control_reg(dir).raw, .divider = div_reg(dir).raw };
        }

        fn enable_xtal(comptime dir: []const u8) void {
            control_reg(dir).modify_one(prefix ++ dir ++ "_CLK_SRC_SEL", 0);
            control_reg(dir).modify_one(prefix ++ dir ++ "_CLK_EN", 1);
        }

        fn set_divider(comptime dir: []const u8, integer: u8, f: logic.Coefficients) void {
            // ESP-IDF v6.1.1 i2s_ll.h: i2s_ll_*_set_raw_clk_div.
            const field = prefix ++ dir ++ "_DIV_";
            const reg = div_reg(dir);
            control_reg(dir).modify_one(field ++ "N", 2);
            reg.modify_one(field ++ "YN1", 0);
            reg.modify_one(field ++ "Y", 1);
            reg.modify_one(field ++ "Z", 0);
            reg.modify_one(field ++ "X", 0);
            reg.modify_one(field ++ "YN1", f.yn1);
            reg.modify_one(field ++ "Z", f.z);
            reg.modify_one(field ++ "Y", f.y);
            reg.modify_one(field ++ "X", f.x);
            control_reg(dir).modify_one(field ++ "N", integer);
        }

        fn restore_divider(self: @This(), comptime dir: []const u8) void {
            const control: @TypeOf(control_reg(dir).read()) = @bitCast(self.control);
            const div: @TypeOf(div_reg(dir).read()) = @bitCast(self.divider);
            const field = prefix ++ dir ++ "_DIV_";
            set_divider(dir, @field(control, field ++ "N"), .{
                .x = @field(div, field ++ "X"),
                .y = @field(div, field ++ "Y"),
                .z = @field(div, field ++ "Z"),
                .yn1 = @field(div, field ++ "YN1"),
            });
        }
    };

    const Loan = struct {
        mask: gpio_impl.PinMask,
        outputs: [3]?Output,
        input: ?gpio.Pin,
        input_enabled: bool,
        input_sel: u32,
        tx_clock: Clock,
        rx_clock: Clock,
        force_norst: u1,

        fn set_outputs(self: @This(), enabled: bool) void {
            for (self.outputs) |maybe| if (maybe) |output| output.pin.set_output_enabled(enabled);
        }

        fn restore(self: @This()) void {
            self.tx_clock.restore_divider("TX");
            self.rx_clock.restore_divider("RX");
            ctrl.modify_one(prefix ++ "FORCE_NORST", self.force_norst);
            Clock.control_reg("TX").write_raw(self.tx_clock.control);
            Clock.control_reg("RX").write_raw(self.rx_clock.control);
            for (self.outputs) |maybe| if (maybe) |output| output.restore();
            if (self.input) |pin| {
                pin.set_input_enabled(self.input_enabled);
                in_sel.write_raw(self.input_sel);
            }
        }
    };

    return struct {
        pub fn Port(comptime channel: u3) type {
            const Pair = gdma.I2sPair(channel);
            return struct {
                const Self = @This();

                lease: clocks.PeripheralLease = .{},
                pair: Pair = .{},
                phase: Phase = .off,

                /// Keep this handle stationary from init through deinit.
                pub fn init(self: *Self) Error!void {
                    guard.require_primary();
                    if (microzig.cpu.interrupt.dispatch_masked()) return error.Busy;
                    const cs = microzig.interrupt.enter_critical_section();
                    defer cs.leave();
                    if (self.phase == .fault) return error.Fault;
                    if (self.phase != .off or owners[n] != null) return error.Busy;
                    owners[n] = &self.lease;
                    self.lease.claim(if (n == 0) .i2s0 else .i2s1, .xtal) catch |err| {
                        owners[n] = null;
                        return err;
                    };
                    self.pair.claim(.ahb, if (n == 0) .i2s0_ch0 else .i2s1_ch0) catch |err| {
                        if (err == error.Fault) {
                            self.phase = .fault;
                        } else {
                            self.lease.deinit() catch unreachable;
                            owners[n] = null;
                        }
                        return err;
                    };
                    self.phase = .ready;
                }

                pub fn deinit(self: *Self) Error!void {
                    guard.require_primary();
                    if (microzig.cpu.interrupt.dispatch_masked()) return error.Busy;
                    const cs = microzig.interrupt.enter_critical_section();
                    defer cs.leave();
                    switch (self.phase) {
                        .off => return,
                        .ready => {},
                        .fault => return error.Fault,
                        else => return error.Busy,
                    }
                    if (owners[n] != &self.lease) return error.Unavailable;
                    self.pair.release() catch {
                        self.phase = .fault;
                        return error.Fault;
                    };
                    self.lease.deinit() catch unreachable;
                    owners[n] = null;
                    self.phase = .off;
                }

                /// The caller has checked reset admission in this critical section.
                fn reset_checked(self: *Self) Error!void {
                    ctrl.modify_one(prefix ++ "APB_RST_EN", 1);
                    const asserted = @field(ctrl.read(), prefix ++ "APB_RST_EN") != 0;
                    ctrl.modify_one(prefix ++ "APB_RST_EN", 0);
                    const cleared = @field(ctrl.read(), prefix ++ "APB_RST_EN") == 0;
                    const gate = try self.lease.readback();
                    if (!asserted or !cleared or !gate) return error.Fault;
                    const tx = hw.TX_CONF.read();
                    const rx = hw.RX_CONF.read();
                    if (tx.TX_START != 0 or tx.TX_UPDATE != 0 or rx.RX_START != 0 or rx.RX_UPDATE != 0)
                        return error.Fault;
                }

                /// Lend released pads (hold off, BCK pulled low) and DMA SRAM.
                /// Fault retains the loans until reset. RX is undefined on error.
                pub fn transfer(self: *Self, config: Config, buffers: Transfer, timeout_us: u32) Error!usize {
                    guard.require_primary();
                    if (microzig.cpu.interrupt.dispatch_masked()) return error.Busy;
                    const tx = buffers.tx != null;
                    const rx = buffers.rx != null;
                    var budget: dma.Budget = undefined;
                    var frames: usize = undefined;
                    const loan = setup: {
                        const cs = microzig.interrupt.enter_critical_section();
                        defer cs.leave();
                        switch (self.phase) {
                            .off => return error.Unavailable,
                            .ready => {},
                            .fault => return error.Fault,
                            else => return error.Busy,
                        }
                        if (owners[n] != &self.lease) return error.Unavailable;
                        const bck = config.bck;
                        const ws = config.ws;
                        const tx_pin = if (tx) config.tx_data orelse return error.InvalidConfig else null;
                        const rx_pin = if (rx) config.rx_data orelse return error.InvalidConfig else null;
                        if (bck == ws or bck == tx_pin or bck == rx_pin or ws == tx_pin or ws == rx_pin)
                            return error.InvalidConfig;
                        if (config.clock_divider < 2 or config.bck_divider > 64 or
                            config.bck_divider < @as(u7, if (tx and rx) 8 else 3)) return error.InvalidConfig;
                        const fraction = try logic.coefficients(config.fraction);
                        const bits = @backingInt(config.bits);
                        frames = try logic.frame_count(bits, if (buffers.tx) |data| data.len else null, if (buffers.rx) |data| data.len else null);
                        try validate_buffers(buffers);
                        var mask: gpio_impl.PinMask = 0;
                        for ([_]?gpio.Pin{ bck, ws, tx_pin, rx_pin }) |maybe| if (maybe) |pin| {
                            try check_pad(pin);
                            mask |= pad_mask(pin);
                        };
                        if (pad_loans & mask != 0) return error.Busy;
                        if (timeout_us < try logic.minimum_timeout(bits, frames, tx, config.clock_divider, config.bck_divider, config.fraction, self.lease.rate_hz))
                            return error.InvalidDeadline;
                        budget = try dma.Budget.init(0, timeout_us, timeout_us *| 400, systimer.ticks_per_us());
                        try self.lease.check_reset();
                        if (rx) self.pair.preflight(.rx) catch return self.fault();
                        if (tx) self.pair.preflight(.tx) catch return self.fault();
                        budget.start = try tick();
                        const saved: Loan = .{
                            .mask = mask,
                            .outputs = .{ Output.save(bck), Output.save(ws), if (tx_pin) |pin| Output.save(pin) else null },
                            .input = rx_pin,
                            .input_enabled = if (rx_pin) |pin| gpio_impl.get_input_enabled(@backingInt(pin)) else false,
                            .input_sel = if (rx) in_sel.raw else 0,
                            .tx_clock = Clock.save("TX"),
                            .rx_clock = Clock.save("RX"),
                            .force_norst = @field(ctrl.read(), prefix ++ "FORCE_NORST"),
                        };
                        pad_loans |= mask;
                        self.phase = .setup;
                        Clock.enable_xtal("TX");
                        Clock.enable_xtal("RX");
                        ctrl.modify_one(prefix ++ "FORCE_NORST", 0);
                        self.reset_checked() catch return self.fault();
                        Clock.set_divider("TX", config.clock_divider, fraction);
                        Clock.set_divider("RX", config.clock_divider, fraction);
                        configure(config, buffers, saved);
                        break :setup saved;
                    };
                    var result = self.run(config, buffers, &budget, frames, loan);
                    const captured = self.cleanup(loan) catch return self.fault();
                    if (result) |_| {
                        if (captured) |err| result = err;
                    } else |_| {}
                    return result;
                }

                fn fault(self: *Self) error{Fault} {
                    const cs = microzig.interrupt.enter_critical_section();
                    defer cs.leave();
                    self.phase = .fault;
                    return error.Fault;
                }

                fn configure(config: Config, buffers: Transfer, loan: Loan) void {
                    const tx = buffers.tx != null;
                    const rx = buffers.rx != null;
                    const width: u5 = @intCast(@backingInt(config.bits) - 1);
                    const divider: u6 = @intCast(config.bck_divider - 1);
                    if (tx) {
                        var slots: @TypeOf(hw.TX_TDM_CTRL.read()) = @bitCast(@as(u32, 0));
                        slots.TX_TDM_CHAN0_EN = 1;
                        slots.TX_TDM_CHAN1_EN = 1;
                        slots.TX_TDM_TOT_CHAN_NUM = 1;
                        hw.TX_TDM_CTRL.write(slots);
                        hw.TX_CONF1.write(.{ .TX_TDM_WS_WIDTH = width, .TX_BITS_MOD = width, .TX_HALF_SAMPLE_BITS = width, .TX_TDM_CHAN_BITS = width });
                        hw.HW_SYNC_CONF.write(.{ .TX_HW_SYNC_EN = 0 });
                        hw.TX_CONF.write(.{ .TX_TDM_EN = 1, .TX_BCK_DIV_NUM = divider, .TX_STOP_EN = 1, .TX_MSB_SHIFT = 1, .TX_PCM_BYPASS = 1, .SIG_LOOPBACK = @intFromBool(rx) });
                    }
                    if (rx) {
                        var slots: @TypeOf(hw.RX_TDM_CTRL.read()) = @bitCast(@as(u32, 0));
                        slots.RX_TDM_PDM_CHAN0_EN = 1;
                        slots.RX_TDM_PDM_CHAN1_EN = 1;
                        slots.RX_TDM_TOT_CHAN_NUM = 1;
                        hw.RX_TDM_CTRL.write(slots);
                        hw.RX_CONF1.write(.{ .RX_TDM_WS_WIDTH = width, .RX_BITS_MOD = width, .RX_HALF_SAMPLE_BITS = width, .RX_TDM_CHAN_BITS = width });
                        if (n == 0) hw.RX_RECOMB_CTRL.write(.{ .RX_RECOMB_EN = 0 });
                        hw.DESTINATION.write(.{ .RX_DESTINATION = 0 });
                        hw.RXEOF_NUM.write(.{ .RX_EOF_NUM = @intCast(buffers.rx.?.len) });
                        hw.RX_CONF.write(.{ .RX_TDM_EN = 1, .RX_BCK_DIV_NUM = divider, .RX_STOP_MODE = 1, .RX_DONE_MODE = 0, .RX_MSB_SHIFT = 1, .RX_PCM_BYPASS = 1, .RX_SLAVE_MOD = @intFromBool(tx) });
                        loan.input.?.set_input_enabled(true);
                        loan.input.?.connect_input_to_peripheral(.{ .signal = sd_in });
                    }
                    loan.outputs[0].?.route(if (tx) tx_bck else rx_bck);
                    loan.outputs[1].?.route(if (tx) tx_ws else rx_ws);
                    if (loan.outputs[2]) |out| out.route(sd_out);
                    if (tx) {
                        hw.TX_CONF.modify(.{ .TX_RESET = 1, .TX_FIFO_RESET = 1 });
                        hw.TX_CONF.modify(.{ .TX_RESET = 0, .TX_FIFO_RESET = 0 });
                        hw.FIFO_CNT.write(.{ .TX_FIFO_CNT_RST = 1 });
                        hw.FIFO_CNT.write(.{});
                        hw.BCK_CNT.write(.{ .TX_BCK_CNT_RST = 1 });
                        hw.BCK_CNT.write(.{});
                    }
                    if (rx) {
                        hw.RX_CONF.modify(.{ .RX_RESET = 1, .RX_FIFO_RESET = 1 });
                        hw.RX_CONF.modify(.{ .RX_RESET = 0, .RX_FIFO_RESET = 0 });
                    }
                    hw.INT_ENA.write_raw(0);
                    if (tx) hw.TX_CONF.modify_one("TX_UPDATE", 1);
                    if (rx) hw.RX_CONF.modify_one("RX_UPDATE", 1);
                }

                fn run(self: *Self, config: Config, buffers: Transfer, budget: *dma.Budget, frames: usize, loan: Loan) Error!usize {
                    const tx = buffers.tx != null;
                    const rx = buffers.rx != null;
                    while (true) {
                        try begin_poll(budget);
                        if ((!tx or hw.TX_CONF.read().TX_UPDATE == 0) and
                            (!rx or hw.RX_CONF.read().RX_UPDATE == 0)) break;
                    }
                    {
                        const cs = microzig.interrupt.enter_critical_section();
                        defer cs.leave();
                        hw.INT_CLR.write(.{ .RX_DONE_INT_CLR = 1, .TX_DONE_INT_CLR = 1, .RX_HUNG_INT_CLR = 1, .TX_HUNG_INT_CLR = 1, .TX_SYNC_INT_CLR = 1 });
                        if (buffers.rx) |data| {
                            try check_time(budget, true);
                            self.pair.arm(.rx, buffers.rx_descriptor.?, data);
                        }
                        if (buffers.tx) |data| {
                            try check_time(budget, true);
                            self.pair.arm(.tx, buffers.tx_descriptor.?, data);
                        }
                        try check_time(budget, true);
                        loan.set_outputs(true);
                        if (rx) hw.RX_CONF.modify_one("RX_START", 1);
                        if (tx) hw.TX_CONF.modify_one("TX_START", 1);
                        self.phase = .active;
                    }
                    var rx_done = !rx;
                    var tx_done = !tx;
                    while (true) {
                        try begin_poll(budget);
                        const rx_dma = dma.interrupt_snapshot(.ahb, .rx, if (rx) Pair.events(.rx) else 0);
                        const tx_dma = dma.interrupt_snapshot(.ahb, .tx, if (tx) Pair.events(.tx) else 0);
                        const status = hw.INT_RAW.read();
                        const provisional: Error!bool = observed: {
                            if (rx_dma.failed or tx_dma.failed) break :observed error.DmaFault;
                            if (rx and status.RX_DONE_INT_RAW != 0) break :observed error.RxFifoFull;
                            if (!rx_done and rx_dma.eof and Pair.parked(.rx)) {
                                rx_done = logic.rx_length(descriptor_control(buffers.rx_descriptor.?), buffers.rx.?.len) catch |err|
                                    break :observed err;
                            }
                            if (!tx_done and status.TX_DONE_INT_RAW != 0 and hw.STATE.read().TX_IDLE != 0) {
                                if (!logic.tx_wire_complete(@backingInt(config.bits), frames, hw.FIFO_CNT.read().TX_FIFO_CNT, hw.BCK_CNT.read().TX_BCK_CNT))
                                    break :observed error.Underrun;
                                tx_done = tx_dma.eof and Pair.parked(.tx) and
                                    descriptor_control(buffers.tx_descriptor.?) & dma.owner_bit == 0;
                            }
                            break :observed rx_done and tx_done;
                        };
                        if (provisional) |done| {
                            if (!done) continue;
                        } else |_| {}
                        try check_time(budget, false);
                        _ = try provisional;
                        return if (buffers.rx) |data| data.len else 0;
                    }
                }

                fn cleanup(self: *Self, loan: Loan) Error!?Error {
                    const status = reset: {
                        const cs = microzig.interrupt.enter_critical_section();
                        defer cs.leave();
                        self.phase = .cleanup;
                        loan.set_outputs(false);
                        hw.TX_CONF.modify_one("TX_START", 0);
                        hw.RX_CONF.modify_one("RX_START", 0);
                        try self.lease.check_reset();
                        const raw = hw.INT_RAW.read();
                        try self.reset_checked();
                        break :reset raw;
                    };
                    const events = try self.pair.quiesce();
                    {
                        const cs = microzig.interrupt.enter_critical_section();
                        defer cs.leave();
                        loan.restore();
                        pad_loans &= ~loan.mask;
                        self.phase = .ready;
                    }
                    if (loan.input != null and status.RX_DONE_INT_RAW != 0) return @as(?Error, error.RxFifoFull);
                    inline for (.{ .rx, .tx }) |dir_value| {
                        const dir: dma.Direction = dir_value;
                        const slot = @backingInt(dir);
                        if (dma.interrupt_snapshot(.ahb, dir, events.before[slot] | events.after[slot]).failed)
                            return @as(?Error, error.DmaFault);
                    }
                    return null;
                }
            };
        }
    };
}
