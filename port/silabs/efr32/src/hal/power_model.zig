//! A register-level model of the blocks used by the low-power driver.
const std = @import("std");
const mz = @import("microzig");
const hal = @import("../hal.zig");
const p = mz.chip.peripherals;
const core = mz.cpu.peripherals;
const cmu = p.CMU;
const rtc = p.SYSRTC0;
const burtc = p.BURTC;
const timer = p.TIMER1;
const gpio = p.GPIO;
const dpll = p.DPLL0;
const hfxo = p.HFXO0;
const lfxo = p.LFXO;
const mailbox = p.SEMAILBOX_HOST;
const aes = p.RADIOAES;

// EFR32xG24 RM Table 12.3 and the MG24 vector table. These are
// qualifying peripheral events at the NVIC input. Reset pin and power
// cycling take the reset path instead of dispatching an IRQ.
const em2_wake_irqs = [_]mz.cpu.Interrupt{
    .LETIMER0,   .LFXO,       .LFRCO,      .WDOG0, .WDOG1, .I2C0,
    .EUSART0_RX, .EUSART0_TX, .IADC,       .ACMP0, .ACMP1, .VDAC0,
    .VDAC1,      .SYSRTC_APP, .SYSRTC_SEQ, .BURTC, .EMU,   .GPIO_EVEN,
    .GPIO_ODD,
};

pub var device: Model = .{};

fn word(register: anytype, fields: anytype) u32 {
    return @bitCast(hal.register_value(register, fields));
}

const bit = hal.field_mask;

pub const Backend = struct {
    pub fn read(register: anytype) @Int(.unsigned, @bitSizeOf(@typeInfo(@TypeOf(register)).pointer.child)) {
        return @truncate(device.read(@intFromPtr(register)));
    }

    pub fn write(register: anytype, value: anytype) void {
        device.write(@intFromPtr(register), value);
    }

    pub fn dsb() void {
        device.step();
        device.gates = .{ device.get(&cmu.CLKEN0), device.get(&cmu.CLKEN1) };
        device.barrier = true;
        device.mailbox_needs_barrier = false;
    }

    pub fn dmb() void {
        device.aes_barriers += 1;
    }

    pub fn isb() void {}

    pub fn wfi() void {
        device.wait();
    }

    pub fn foreground() bool {
        return !device.masked and !device.in_handler;
    }

    pub fn interrupts_enabled() bool {
        return !device.masked;
    }

    pub fn mask() void {
        device.masked = true;
        device.step();
    }

    pub fn unmask() void {
        std.debug.assert(device.get(&core.scb.SCR) & bit(&core.scb.SCR, &.{"SLEEPDEEP"}) == 0);
        device.masked = false;
        device.step();
    }
};

const Register = struct { address: usize, value: u32 };
const Sync = struct { status: usize, flag: u32, end: u32, target: usize, value: u32 };

pub const Model = struct {
    application_handler: ?*const fn (mz.cpu.Interrupt) void = null,
    aes_looks: usize = 0,
    aes_barriers: usize = 0,
    radio_active: bool = false,
    mailbox_looks: usize = 0,
    mailbox_answers: usize = 0,
    mailbox_needs_barrier: bool = false,
    looks_at_wait: ?usize = null,
    mailbox_answer_at: ?u32 = null,
    registers: [192]Register = undefined,
    count: usize = 0,
    syncing: [12]Sync = undefined,
    sync_count: usize = 0,
    micros: u32 = 0,
    cycles: u32 = 0,
    gates: [2]u32 = @splat(0),
    masked: bool = false,
    in_handler: bool = false,
    barrier: bool = false,
    deep_waits: usize = 0,
    light_waits: usize = 0,
    gpio_handlers: [2]usize = @splat(0),
    lfxo_at: ?u32 = null,
    em4_entries: usize = 0,
    em4_progress: u4 = 0,
    em4_blocked: bool = true,
    burtc_unlocked: bool = false,
    burtc_start_stalled: bool = false,
    slow_stopped: bool = false,
    dpll_lock_us: u32 = 40,
    dpll_locked: bool = true,
    timer_fraction: u32 = 0,
    sleeping_deep: bool = false,
    on_step: ?*const fn () void = null,
    on_em4_reset: ?*const fn () noreturn = null,
    gpio_flags_delivered: u32 = 0,
    timer_handlers: usize = 0,
    reset_wake_pins: u32 = 0,
    hfxo_start_us: u32 = 20,
    stuck_register: ?usize = null,
    stuck_bits: u32 = 0,
    before_access: ?*const fn (usize, bool) void = null,

    fn slot(self: *Model, address: usize) *u32 {
        for (self.registers[0..self.count]) |*reg| {
            if (reg.address == address) return &reg.value;
        }
        self.registers[self.count] = .{ .address = address, .value = 0 };
        defer self.count += 1;
        return &self.registers[self.count].value;
    }

    pub fn get(self: *Model, register: anytype) u32 {
        return self.slot(@intFromPtr(register)).*;
    }

    pub fn seed(self: *Model, register: anytype, value: u32) void {
        self.slot(@intFromPtr(register)).* = value;
    }

    fn set(self: *Model, register: anytype, bits: u32) void {
        self.slot(@intFromPtr(register)).* |= bits;
    }

    pub fn reset(self: *Model) void {
        self.* = .{};
        self.gates[0] = bit(&cmu.CLKEN0, &.{
            "TIMER1", "SYSRTC0", "GPIO", "HFXO0", "DPLL0", "LFXO",
        });
        self.gates[1] = bit(&cmu.CLKEN1, &.{"MSC"});
        self.seed(&cmu.CLKEN0, self.gates[0]);
        self.seed(&cmu.CLKEN1, self.gates[1]);
        self.seed(&cmu.SYSRTC0CLKCTRL, word(&cmu.SYSRTC0CLKCTRL, .{ .CLKSEL = .LFXO }));
        self.seed(&gpio.P0.DIN, 1 << 5);
        self.seed(&gpio.P2.DIN, 1 << 0);
        self.seed(&lfxo.CTRL, bit(&lfxo.CTRL, &.{"FORCEEN"}));
        self.seed(&p.EMU.RSTCAUSE, 1);
        self.seed(&timer.TOP, 0xffff);
        self.seed(&hfxo.STATUS, bit(&hfxo.STATUS, &.{ "ENS", "RDY" }));
        self.seed(&hfxo.XTALCFG, 0x0bb0_0820); // Its reset value.
        self.seed(&dpll.EN, bit(&dpll.EN, &.{"EN"}));
        self.seed(&dpll.STATUS, bit(&dpll.STATUS, &.{"ENS"}));
        self.seed(&dpll.IF, bit(&dpll.IF, &.{"LOCK"}));
        self.seed(&cmu.DPLLREFCLKCTRL, word(&cmu.DPLLREFCLKCTRL, .{ .CLKSEL = .HFXO }));
        self.seed(&cmu.SYSCLKCTRL, word(&cmu.SYSCLKCTRL, .{
            .CLKSEL = .HFRCODPLL,
            .PCLKPRESC = .DIV2,
            .RHCLKPRESC = .DIV2,
        }));
        self.seed(&cmu.EM01GRPACLKCTRL, word(&cmu.EM01GRPACLKCTRL, .{ .CLKSEL = .HFRCODPLL }));
        self.seed(&cmu.EM01GRPCCLKCTRL, word(&cmu.EM01GRPCCLKCTRL, .{ .CLKSEL = .HFRCODPLL }));
    }

    // RM §9.5.3.3. RDY is a status and a latched interrupt source.
    pub fn start_sleep_clock(self: *Model) void {
        self.set(&lfxo.STATUS, bit(&lfxo.STATUS, &.{"RDY"}));
        self.set(&lfxo.IF, bit(&lfxo.IF, &.{"RDY"}));
    }

    // RM §8.4.1 and §4.2.4.3. The nonsecure peripheral aperture
    // has 16 KiB slots with 4 KiB base, SET, CLR and TGL windows.
    fn check_gate(self: *Model, address: usize) void {
        const block = address & ~@as(usize, 0x3fff);
        inline for (.{
            .{ p.TIMER0, 0, "TIMER0" },   .{ timer, 0, "TIMER1" },          .{ p.TIMER2, 0, "TIMER2" },
            .{ p.TIMER3, 0, "TIMER3" },   .{ p.TIMER4, 0, "TIMER4" },       .{ p.USART0, 0, "USART0" },
            .{ p.EUSART0, 1, "EUSART0" }, .{ p.EUSART1, 1, "EUSART1" },     .{ p.MSC, 1, "MSC" },
            .{ gpio, 0, "GPIO" },         .{ p.BURAM, 0, "BURAM" },         .{ burtc, 0, "BURTC" },
            .{ rtc, 0, "SYSRTC0" },       .{ hfxo, 0, "HFXO0" },            .{ lfxo, 0, "LFXO" },
            .{ dpll, 0, "DPLL0" },        .{ mailbox, 1, "SEMAILBOXHOST" }, .{ aes, 0, "RADIOAES" },
        }) |gate| {
            if (block == @intFromPtr(gate[0])) {
                const reg = if (gate[1] == 0) &cmu.CLKEN0 else &cmu.CLKEN1;
                std.debug.assert(self.gates[gate[1]] & bit(reg, &.{gate[2]}) != 0);
                return;
            }
        }
    }

    fn read(self: *Model, address: usize) u32 {
        std.debug.assert(!self.mailbox_needs_barrier);
        self.step();
        if (self.before_access) |event| event(address, false);
        self.check_gate(address);
        if (address == @intFromPtr(&core.dwt.CYCCNT)) return self.cycles;
        if (address == @intFromPtr(&aes.STATUS)) {
            // RM §8.5.27. The radio clock must be enabled as well as the bus gate.
            std.debug.assert(self.barrier and self.masked);
            std.debug.assert(self.get(&cmu.RADIOCLKCTRL) & bit(&cmu.RADIOCLKCTRL, &.{"EN"}) != 0);
            self.aes_looks += 1;
        }
        // RM §11.3.2: RXINT indicates the response is available.
        // These trials use a header-only response, consumed by RX_HEADER.
        if (address == @intFromPtr(&mailbox.RX_STATUS)) {
            std.debug.assert(!self.masked);
            self.mailbox_looks += 1;
        }
        if (address == @intFromPtr(&mailbox.RX_HEADER)) {
            std.debug.assert(!self.masked and self.get(&mailbox.RX_STATUS) & bit(&mailbox.RX_STATUS, &.{"RXINT"}) != 0);
            self.seed(&mailbox.RX_STATUS, 0);
            self.mailbox_answers += 1;
            self.mailbox_needs_barrier = true;
        }
        // RM §4.2.4.4.4: reads of LFSYNC registers return the pending value.
        switch (address) {
            @intFromPtr(&rtc.GRP0_CTRL), @intFromPtr(&rtc.GRP0_CMP0VALUE), @intFromPtr(&burtc.CNT), @intFromPtr(&burtc.PRECNT), @intFromPtr(&burtc.COMP) => {
                for (self.syncing[0..self.sync_count]) |transfer| {
                    if (transfer.target == address) return transfer.value;
                }
            },
            else => {},
        }
        return self.slot(address).*;
    }

    fn write(self: *Model, address: usize, value: u32) void {
        self.step();
        if (self.before_access) |event| event(address, true);
        self.check_gate(address);
        self.barrier = false;
        if (self.nvic_write(address, value)) return;

        const alias = if (address < 0xe000_0000) address & 0x3000 else 0;
        const base = address - alias;
        const reg = self.slot(base);
        const current = reg.*;
        const next = switch (alias) {
            0 => value,
            0x1000 => current | value,
            0x2000 => current & ~value,
            0x3000 => current ^ value,
            else => unreachable,
        };
        if (alias == 0 and is_flag(base)) return;
        if (self.peripheral_write(base, current, next)) return;
        reg.* = next;
    }

    // RM §4.2.4.4.6: IF writes take effect only through an alias.
    fn is_flag(address: usize) bool {
        return switch (address) {
            @intFromPtr(&burtc.IF), @intFromPtr(&rtc.GRP0_IF), @intFromPtr(&gpio.IF), @intFromPtr(&timer.IF), @intFromPtr(&dpll.IF), @intFromPtr(&hfxo.IF), @intFromPtr(&lfxo.IF), @intFromPtr(&p.EMU.IF) => true,
            else => false,
        };
    }

    fn peripheral_write(self: *Model, address: usize, current: u32, value: u32) bool {
        switch (address) {
            @intFromPtr(&p.EMU.CMD) => {
                if (value & bit(&p.EMU.CMD, &.{"RSTCAUSECLR"}) != 0) self.seed(&p.EMU.RSTCAUSE, 0);
            },
            @intFromPtr(&p.EMU.EM4CTRL) => self.em4(value),

            @intFromPtr(&timer.CFG), @intFromPtr(&timer.CC[0].CFG), @intFromPtr(&timer.CC[1].CFG) => {
                std.debug.assert(self.get(&timer.EN) == 0);
            },
            @intFromPtr(&timer.CMD) => {
                self.counter_command(timer, value, null);
                // Measured on channel 0: a start on the compare value matches.
                if (value & bit(&timer.CMD, &.{"START"}) != 0) self.compare_timer(0);
            },
            // Measured: turning detection on latches the flag of a quiet pin.
            @intFromPtr(&gpio.EM4WUEN) => {
                const wake: @TypeOf(gpio.EM4WUEN.read()) = @bitCast(value & ~current);
                self.set(&gpio.IF, @as(u32, @backingInt(wake.EM4WUEN)) << @bitOffsetOf(@TypeOf(gpio.IF.read()), "EM4WU"));
            },
            @intFromPtr(&timer.EN) => {
                if (current & 1 != 0 and value & 1 == 0) {
                    self.disable_unit(timer, 3);
                    self.seed(&timer.CNT, 0);
                    self.seed(&timer.TOP, 0xffff);
                    self.seed(&timer.IF, 0);
                    self.seed(&timer.CC[0].OC, 0);
                    self.seed(&timer.CC[1].OC, 0);
                    return true;
                }
            },
            @intFromPtr(&timer.CNT), @intFromPtr(&timer.TOP), @intFromPtr(&timer.CC[0].OC), @intFromPtr(&timer.CC[1].OC) => {
                std.debug.assert(self.get(&timer.EN) & 1 != 0);
            },
            @intFromPtr(&burtc.LOCK) => {
                self.burtc_unlocked = value == word(&burtc.LOCK, .{ .LOCKKEY = .UNLOCK });
            },
            @intFromPtr(&burtc.CFG) => std.debug.assert(self.burtc_unlocked and self.get(&burtc.EN) == 0),
            @intFromPtr(&burtc.EN) => {
                std.debug.assert(self.burtc_unlocked);
                if (current & 1 != 0 and value & 1 == 0) {
                    std.debug.assert(self.get(&burtc.SYNCBUSY) == 0 and self.get(&burtc.STATUS) == 0);
                    self.disable_unit(burtc, 5);
                    self.seed(&burtc.IF, 0);
                    return true;
                }
            },
            @intFromPtr(&burtc.CMD) => {
                self.counter_command(burtc, value, &burtc.SYNCBUSY);
            },
            @intFromPtr(&burtc.CNT), @intFromPtr(&burtc.PRECNT), @intFromPtr(&burtc.COMP) => {
                const flag = switch (address) {
                    @intFromPtr(&burtc.CNT) => bit(&burtc.SYNCBUSY, &.{"CNT"}),
                    @intFromPtr(&burtc.PRECNT) => bit(&burtc.SYNCBUSY, &.{"PRECNT"}),
                    else => bit(&burtc.SYNCBUSY, &.{"COMP"}),
                };
                std.debug.assert(self.burtc_unlocked and self.get(&burtc.EN) & 1 != 0);
                self.sync(&burtc.SYNCBUSY, flag, 124, address, value);
                return true;
            },
            @intFromPtr(&rtc.CFG) => std.debug.assert(self.get(&rtc.EN) == 0),
            @intFromPtr(&rtc.CMD) => self.counter_command(rtc, value, &rtc.SYNCBUSY),
            @intFromPtr(&rtc.GRP0_CTRL), @intFromPtr(&rtc.GRP0_CMP0VALUE) => {
                const flag = if (address == @intFromPtr(&rtc.GRP0_CTRL))
                    bit(&rtc.GRP0_SYNCBUSY, &.{"CTRL"})
                else
                    bit(&rtc.GRP0_SYNCBUSY, &.{"CMP0VALUE"});
                std.debug.assert(self.get(&rtc.EN) & 1 != 0);
                self.sync(&rtc.GRP0_SYNCBUSY, flag, 124, address, value);
                return true;
            },
            @intFromPtr(&dpll.EN) => {
                if (value & 1 == 0 and current & 1 != 0) {
                    self.check_dpll_muxes();
                    self.dpll_locked = false;
                    self.seed(&dpll.EN, 0);
                    self.sync(&dpll.EN, bit(&dpll.EN, &.{"DISABLING"}), 8, @intFromPtr(&dpll.STATUS), 0);
                    return true;
                }
                if (value & 1 != 0 and current & 1 == 0) {
                    std.debug.assert(current == 0 and self.get(&hfxo.STATUS) & bit(&hfxo.STATUS, &.{"RDY"}) != 0);
                    std.debug.assert(self.get(&cmu.DPLLREFCLKCTRL) == word(&cmu.DPLLREFCLKCTRL, .{ .CLKSEL = .HFXO }));
                    self.check_dpll_muxes();
                    self.seed(&dpll.STATUS, bit(&dpll.STATUS, &.{"ENS"}));
                    self.sync(&dpll.STATUS, 0, self.dpll_lock_us, @intFromPtr(&dpll.IF), bit(&dpll.IF, &.{"LOCK"}));
                }
            },
            @intFromPtr(&cmu.DPLLREFCLKCTRL) => std.debug.assert(self.get(&dpll.EN) == 0 and self.get(&dpll.STATUS) == 0),
            @intFromPtr(&hfxo.CTRL) => {
                const force = bit(&hfxo.CTRL, &.{"FORCEEN"});
                if (value & force != 0 and current & force == 0) {
                    self.set(&hfxo.STATUS, bit(&hfxo.STATUS, &.{"ENS"}));
                    self.sync(&hfxo.STATUS, 0, self.hfxo_start_us, @intFromPtr(&hfxo.STATUS), bit(&hfxo.STATUS, &.{ "ENS", "RDY" }));
                }
            },
            @intFromPtr(&cmu.SYSCLKCTRL) => {
                const clk: @TypeOf(cmu.SYSCLKCTRL.read()) = @bitCast(value);
                self.check_clock(clk.CLKSEL);
            },
            @intFromPtr(&cmu.EM01GRPACLKCTRL) => {
                const clk: @TypeOf(cmu.EM01GRPACLKCTRL.read()) = @bitCast(value);
                self.check_clock(clk.CLKSEL);
            },
            @intFromPtr(&cmu.EM01GRPCCLKCTRL) => {
                const clk: @TypeOf(cmu.EM01GRPCCLKCTRL.read()) = @bitCast(value);
                self.check_clock(clk.CLKSEL);
            },
            else => {},
        }
        return false;
    }

    // RM §9.4.3 and §8.3.8. A selected clock must be stable and the
    // reference mux can change only once the DPLL is disabled.
    fn check_clock(self: *Model, clock: anytype) void {
        switch (clock) {
            .HFRCODPLL => std.debug.assert(self.get(&dpll.EN) & 1 != 0 and self.dpll_locked),
            .HFXO => std.debug.assert(self.get(&hfxo.STATUS) & bit(&hfxo.STATUS, &.{"RDY"}) != 0),
            else => {},
        }
    }

    fn check_dpll_muxes(self: *Model) void {
        inline for (.{ &cmu.SYSCLKCTRL, &cmu.EM01GRPACLKCTRL, &cmu.EM01GRPCCLKCTRL }) |reg| {
            const clock: @TypeOf(reg.read()) = @bitCast(self.get(reg));
            std.debug.assert(clock.CLKSEL != .HFRCODPLL);
        }
    }

    // RM §4.2.4.4.4–5. Each synchronized bit remains busy for its
    // transfer. An independent DWT clock keeps advancing if LF stops.
    fn sync(self: *Model, status: anytype, flag: u32, delay: u32, target: usize, value: u32) void {
        std.debug.assert(self.get(status) & flag == 0);
        self.set(status, flag);
        self.syncing[self.sync_count] = .{
            .status = @intFromPtr(status),
            .flag = flag,
            .end = self.micros + delay,
            .target = target,
            .value = value,
        };
        self.sync_count += 1;
    }

    fn disable_unit(self: *Model, block: anytype, delay: u32) void {
        self.seed(&block.EN, 0);
        self.seed(&block.STATUS, 0);
        self.sync(&block.EN, bit(&block.EN, &.{"DISABLING"}), delay, @intFromPtr(&block.EN), 0);
    }

    // RM §15.3.3, §16.3.2 and §19.3.1.
    fn counter_command(self: *Model, block: anytype, command: u32, busy: anytype) void {
        std.debug.assert(self.get(&block.EN) & 1 != 0);
        if (@TypeOf(block) == @TypeOf(burtc)) std.debug.assert(self.burtc_unlocked);
        const running = if (command & bit(&block.CMD, &.{"START"}) != 0) bit(&block.STATUS, &.{"RUNNING"}) else 0;
        if (@TypeOf(busy) == @TypeOf(null)) {
            self.seed(&block.STATUS, running);
        } else {
            const flag = if (running != 0) bit(busy, &.{"START"}) else bit(busy, &.{"STOP"});
            self.sync(busy, flag, 124, @intFromPtr(&block.STATUS), running);
        }
    }

    fn step(self: *Model) void {
        self.micros += 1;
        std.debug.assert(self.micros <= 250_000);
        const sysclk: @TypeOf(cmu.SYSCLKCTRL.read()) = @bitCast(self.get(&cmu.SYSCLKCTRL));
        self.cycles +%= switch (sysclk.CLKSEL) {
            .HFRCODPLL => 78,
            .HFXO => 39,
            else => 20,
        };
        if (self.on_step) |event| event();
        if (self.mailbox_answer_at == self.micros)
            self.set(&mailbox.RX_STATUS, bit(&mailbox.RX_STATUS, &.{"RXINT"}));
        var i: usize = 0;
        while (i < self.sync_count) {
            const transfer = self.syncing[i];
            const stuck = self.stuck_register == transfer.status and self.stuck_bits & transfer.flag != 0;
            const block = transfer.status & ~@as(usize, 0x3fff);
            const clock_running = switch (block) {
                @intFromPtr(rtc) => self.lf_available(&cmu.SYSRTC0CLKCTRL),
                @intFromPtr(burtc) => self.lf_available(&cmu.EM4GRPACLKCTRL),
                else => true,
            };
            if (transfer.end <= self.micros and !stuck and clock_running) {
                self.slot(transfer.status).* &= ~transfer.flag;
                switch (transfer.target) {
                    @intFromPtr(&dpll.IF) => {
                        self.dpll_locked = true;
                        self.set(&dpll.IF, transfer.value);
                    },
                    @intFromPtr(&dpll.STATUS) => {
                        // RM §9.4.5.2: disabling resets the interrupt flags.
                        self.seed(&dpll.STATUS, transfer.value);
                        self.seed(&dpll.IF, 0);
                    },
                    @intFromPtr(&burtc.STATUS) => {
                        if (!self.burtc_start_stalled) self.seed(&burtc.STATUS, transfer.value);
                    },
                    else => self.slot(transfer.target).* = transfer.value,
                }
                self.sync_count -= 1;
                self.syncing[i] = self.syncing[self.sync_count];
            } else {
                i += 1;
            }
        }
        if (self.lfxo_at == self.micros) self.start_sleep_clock();
        if (!self.slow_stopped and self.micros % 31 == 0 and self.get(&lfxo.STATUS) & bit(&lfxo.STATUS, &.{"RDY"}) != 0) self.tick_slow();
        if (!self.sleeping_deep and self.get(&timer.STATUS) & bit(&timer.STATUS, &.{"RUNNING"}) != 0) {
            const source: @TypeOf(cmu.EM01GRPACLKCTRL.read()) = @bitCast(self.get(&cmu.EM01GRPACLKCTRL));
            const cfg: @TypeOf(timer.CFG.read()) = @bitCast(self.get(&timer.CFG));
            self.timer_fraction += switch (source.CLKSEL) {
                .HFRCODPLL => 78,
                .HFXO => 39,
                else => 20,
            };
            const divisor = @as(u32, @backingInt(cfg.PRESC)) + 1;
            while (self.timer_fraction >= divisor) {
                self.timer_fraction -= divisor;
                self.tick_timer();
            }
        }
        self.sample_irqs();
        if (!self.masked and !self.in_handler) self.deliver();
    }

    // Both modeled counters use LFXO through separate CMU muxes
    // (RM §8.5.19 and §8.5.24).
    fn lf_available(self: *Model, select: anytype) bool {
        return !self.slow_stopped and self.get(select) == word(select, .{ .CLKSEL = .LFXO }) and
            self.get(&lfxo.STATUS) & bit(&lfxo.STATUS, &.{"RDY"}) != 0;
    }

    // RM §15.3.3: CMP0 matches on the tick after CMP0VALUE.
    // RM §16.3.4–5: BURTC counts prescaled ticks and latches COMP.
    fn tick_slow(self: *Model) void {
        if (self.get(&rtc.STATUS) & bit(&rtc.STATUS, &.{"RUNNING"}) != 0 and
            self.get(&cmu.SYSRTC0CLKCTRL) == word(&cmu.SYSRTC0CLKCTRL, .{ .CLKSEL = .LFXO }))
        {
            const count = self.slot(@intFromPtr(&rtc.CNT));
            count.* +%= 1;
            if (self.get(&rtc.GRP0_CTRL) & bit(&rtc.GRP0_CTRL, &.{"CMP0EN"}) != 0 and count.* == self.get(&rtc.GRP0_CMP0VALUE) +% 1)
                self.set(&rtc.GRP0_IF, bit(&rtc.GRP0_IF, &.{"CMP0"}));
        }
        if (self.get(&burtc.STATUS) & bit(&burtc.STATUS, &.{"RUNNING"}) != 0 and
            self.get(&cmu.EM4GRPACLKCTRL) == word(&cmu.EM4GRPACLKCTRL, .{ .CLKSEL = .LFXO }))
        {
            // Trials use DIV32. A different prescaler changes the wake time.
            const cfg: @TypeOf(burtc.CFG.read()) = @bitCast(self.get(&burtc.CFG));
            const period = @as(u32, 1) << @intCast(@backingInt(cfg.CNTPRESC));
            const pre = self.slot(@intFromPtr(&burtc.PRECNT));
            pre.* = (pre.* + 1) % period;
            if (pre.* == 0) {
                const count = self.slot(@intFromPtr(&burtc.CNT));
                count.* +%= 1;
                if (count.* == self.get(&burtc.COMP)) self.set(&burtc.IF, bit(&burtc.IF, &.{"COMP"}));
                if (count.* == 0) self.set(&burtc.IF, bit(&burtc.IF, &.{"OF"}));
            }
        }
    }

    // RM §19.3.2 and §19.3.4.1: TOP wraps the timer and compare
    // output channels latch their flags independently of IEN.
    fn tick_timer(self: *Model) void {
        const count = self.slot(@intFromPtr(&timer.CNT));
        const top = self.get(&timer.TOP);
        if (count.* == top) {
            count.* = 0;
            self.set(&timer.IF, bit(&timer.IF, &.{"OF"}));
        } else count.* +%= 1;
        inline for (0..2) |channel| self.compare_timer(channel);
    }

    fn compare_timer(self: *Model, comptime channel: u1) void {
        const cfg: @TypeOf(timer.CC[channel].CFG.read()) = @bitCast(self.get(&timer.CC[channel].CFG));
        if (cfg.MODE == .OUTPUTCOMPARE and self.get(&timer.CNT) == self.get(&timer.CC[channel].OC))
            self.set(&timer.IF, bit(&timer.IF, &.{if (channel == 0) "CC0" else "CC1"}));
    }

    // RM §24.3.8 and §24.3.10, DS Table 6.5. EXTI pin selection
    // is within the group of four. EM4WU pads have a fixed mapping.
    pub fn drive_pin(self: *Model, port: u2, pin: u4, high: bool) void {
        const inputs = [_]usize{
            @intFromPtr(&gpio.P0.DIN), @intFromPtr(&gpio.P1.DIN),
            @intFromPtr(&gpio.P2.DIN), @intFromPtr(&gpio.P3.DIN),
        };
        const input = self.slot(inputs[port]);
        const pin_bit = @as(u32, 1) << pin;
        const was_high = input.* & pin_bit != 0;
        if (high) input.* |= pin_bit else input.* &= ~pin_bit;
        if (high != was_high) {
            const edges = if (high) self.get(&gpio.EXTIRISE) else self.get(&gpio.EXTIFALL);
            for (0..16) |line| {
                const shift: u5 = @intCast((line % 8) * 4);
                const ports = if (line < 8) self.get(&gpio.EXTIPSELL) else self.get(&gpio.EXTIPSELH);
                const pins = if (line < 8) self.get(&gpio.EXTIPINSELL) else self.get(&gpio.EXTIPINSELH);
                const target_pin = (line & 12) | ((pins >> shift) & 3);
                const line_bit = @as(u32, 1) << @intCast(line);
                if (ports >> shift & 3 == port and pin == target_pin and edges & line_bit != 0)
                    self.set(&gpio.IF, line_bit);
            }
        }
        const pads = [_]?struct { u2, u4 }{
            .{ 0, 5 }, null,      null,      .{ 1, 1 }, .{ 1, 3 }, null,
            .{ 2, 0 }, .{ 2, 5 }, .{ 2, 7 }, .{ 3, 2 }, .{ 3, 5 },
        };
        for (pads, 0..) |pad, line| {
            const pin_id = pad orelse continue;
            if (pin_id[0] != port or pin_id[1] != pin) continue;
            const wake = @as(u32, 1) << @intCast(line);
            const enable: @TypeOf(gpio.EM4WUEN.read()) = @bitCast(self.get(&gpio.EM4WUEN));
            const polarity: @TypeOf(gpio.EM4WUPOL.read()) = @bitCast(self.get(&gpio.EM4WUPOL));
            if (@backingInt(enable.EM4WUEN) & wake != 0 and high == (@backingInt(polarity.EM4WUPOL) & wake != 0)) {
                self.reset_wake_pins |= wake;
                if (high != was_high)
                    self.set(&gpio.IF, wake << @bitOffsetOf(@TypeOf(gpio.IF.read()), "EM4WU"));
            } else self.reset_wake_pins &= ~wake;
        }
        self.sample_irqs();
    }

    fn nvic_write(self: *Model, address: usize, value: u32) bool {
        for (0..3) |bank| {
            if (address == @intFromPtr(&core.nvic.ISER[bank])) {
                self.set(&core.nvic.ISER[bank], value);
                return true;
            }
            if (address == @intFromPtr(&core.nvic.ICER[bank])) {
                self.slot(@intFromPtr(&core.nvic.ISER[bank])).* &= ~value;
                return true;
            }
            if (address == @intFromPtr(&core.nvic.ICPR[bank])) {
                self.slot(@intFromPtr(&core.nvic.ISPR[bank])).* &= ~value;
                return true;
            }
        }
        return false;
    }

    // Armv8-M ARM, NVIC: asserted interrupt inputs pend even when
    // disabled. Clearing pending does not clear the peripheral input.
    fn irq_register(comptime line: mz.cpu.Interrupt, comptime field: []const u8) *volatile u32 {
        return &@field(core.nvic, field)[@backingInt(line) / 32];
    }

    fn irq_bit(comptime line: mz.cpu.Interrupt) u32 {
        return 1 << (@backingInt(line) % 32);
    }

    pub fn pend(self: *Model, comptime line: mz.cpu.Interrupt) void {
        self.set(irq_register(line, "ISPR"), irq_bit(line));
    }

    pub fn pending(self: *Model, comptime line: mz.cpu.Interrupt) bool {
        return self.get(irq_register(line, "ISPR")) & irq_bit(line) != 0;
    }

    pub fn irq_enabled(self: *Model, comptime line: mz.cpu.Interrupt) bool {
        return self.get(irq_register(line, "ISER")) & irq_bit(line) != 0;
    }

    pub fn enable_irq(self: *Model, comptime line: mz.cpu.Interrupt) void {
        self.set(irq_register(line, "ISER"), irq_bit(line));
    }

    fn active(self: *Model, comptime line: mz.cpu.Interrupt) bool {
        return self.pending(line) and self.irq_enabled(line);
    }

    fn sample_irqs(self: *Model) void {
        const pins = self.get(&gpio.IF) & self.get(&gpio.IEN);
        if (pins & 0x5555_5555 != 0) self.pend(.GPIO_EVEN);
        if (pins & 0xaaaa_aaaa != 0) self.pend(.GPIO_ODD);
        if (self.get(&timer.IF) & self.get(&timer.IEN) != 0) self.pend(.TIMER1);
        if (self.get(&burtc.IF) & self.get(&burtc.IEN) != 0) self.pend(.BURTC);
        if (self.get(&rtc.GRP0_IF) & self.get(&rtc.GRP0_IEN) != 0) self.pend(.SYSRTC_APP);
        if (self.get(&lfxo.IF) & self.get(&lfxo.IEN) != 0) self.pend(.LFXO);
    }

    fn deliver(self: *Model) void {
        inline for (.{ .GPIO_EVEN, .GPIO_ODD, .TIMER1 }, 0..) |line, i| {
            if (self.active(line)) {
                self.slot(@intFromPtr(irq_register(line, "ISPR"))).* &= ~irq_bit(line);
                self.in_handler = true;
                defer self.in_handler = false;
                if (line == .TIMER1) {
                    self.timer_handlers += 1;
                    hal.time.interrupt();
                    // Propagation through the interrupt synchronizer can
                    // re-pend before the handler drops its peripheral flag.
                    if (self.get(&timer.IF) & self.get(&timer.IEN) == 0)
                        self.slot(@intFromPtr(irq_register(line, "ISPR"))).* &= ~irq_bit(line);
                } else {
                    self.gpio_handlers[i] += 1;
                    const parity: u32 = if (i == 0) 0x5555_5555 else 0xaaaa_aaaa;
                    const flags = self.get(&gpio.IF) & parity;
                    self.gpio_flags_delivered |= flags;
                    self.seed(&gpio.IF, self.get(&gpio.IF) & ~flags);
                }
            }
        }
        if (self.application_handler) |handler| {
            inline for (em2_wake_irqs) |line| {
                // GPIO lines already dispatch through the model's shared handlers.
                if (line != .GPIO_EVEN and line != .GPIO_ODD and self.active(line)) {
                    const pending_word = self.slot(@intFromPtr(irq_register(line, "ISPR")));
                    pending_word.* &= ~irq_bit(line);
                    self.in_handler = true;
                    handler(line);
                    self.in_handler = false;
                    // BURTC's asserted input can re-pend while the handler
                    // clears COMP, just as TIMER1 can above.
                    if (line == .BURTC and self.get(&burtc.IF) & self.get(&burtc.IEN) == 0)
                        pending_word.* &= ~irq_bit(line);
                }
            }
        } else {
            std.debug.assert(!self.active(.SYSRTC_APP) and !self.active(.LFXO) and !self.active(.BURTC));
        }
    }

    // Cortex-M33 DGUG, WFI and PRIMASK. RM §12.3.2–3 and Table
    // 12.3: TIMER1 stops in EM2, and SYSRTC and GPIO can wake EM2.
    fn wait(self: *Model) void {
        std.debug.assert(self.masked and self.barrier);
        if (self.looks_at_wait == null) self.looks_at_wait = self.mailbox_looks;
        self.barrier = false;
        const deep = self.get(&core.scb.SCR) & bit(&core.scb.SCR, &.{"SLEEPDEEP"}) != 0;
        if (deep) {
            std.debug.assert(self.get(&timer.STATUS) & bit(&timer.STATUS, &.{"RUNNING"}) == 0);
            std.debug.assert(self.get(&dpll.EN) == 0);
            self.check_dpll_muxes();
            self.deep_waits += 1;
        } else self.light_waits += 1;

        self.sleeping_deep = deep;
        defer self.sleeping_deep = false;
        for (0..200_000) |elapsed| {
            if (self.can_wake(deep, elapsed != 0)) {
                if (deep and elapsed != 0) {
                    self.seed(&hfxo.STATUS, 0);
                    self.set(&p.EMU.IF, bit(&p.EMU.IF, &.{"EM23WAKEUP"}));
                }
                return;
            }
            self.step();
        }
        @panic("WFI has no enabled wake source");
    }

    fn can_wake(self: *Model, deep: bool, entered: bool) bool {
        const system = self.get(&core.scb.ICSR);
        if ((!deep or !entered) and system & bit(&core.scb.ICSR, &.{ "PENDSTSET", "PENDSVSET" }) != 0)
            return true;
        if (deep and entered) {
            inline for (em2_wake_irqs) |line| {
                if (self.active(line)) return true;
            }
            return false;
        }
        for (0..3) |bank| {
            if (self.get(&core.nvic.ISER[bank]) & self.get(&core.nvic.ISPR[bank]) != 0)
                return true;
        }
        return false;
    }

    // RM §12.3.2.3 and §12.5.9 give the alternating entry requests.
    // Check the full driver transaction, including its initial pad-mode write.
    fn em4(self: *Model, value: u32) void {
        // Withdrawal clears the pad mode after a blocked entry or a
        // refusal before the sequence.
        if (value == 0) {
            std.debug.assert(self.em4_progress == 0);
            return;
        }
        const entries = [_]u2{ 0, 2, 3, 2, 3, 2, 3, 2, 3, 2 };
        std.debug.assert(value == word(&p.EMU.EM4CTRL, .{
            .EM4IORETMODE = .EM4EXIT,
            .EM4ENTRY = entries[self.em4_progress],
        }));
        self.em4_progress += 1;
        if (self.em4_progress == entries.len) {
            self.em4_entries += 1;
            self.em4_progress = 0;
            if (self.em4_blocked) return;
            self.sleeping_deep = true;
            for (0..200_000) |_| {
                const timed = self.get(&burtc.IF) & bit(&burtc.IF, &.{"COMP"}) != 0 and
                    self.get(&burtc.EM4WUEN) & bit(&burtc.EM4WUEN, &.{"COMPEM4WUEN"}) != 0;
                if (timed or self.reset_wake_pins != 0) {
                    self.seed(&p.EMU.RSTCAUSE, bit(&p.EMU.RSTCAUSE, &.{"EM4"}));
                    self.set(&gpio.IF, self.reset_wake_pins << @bitOffsetOf(@TypeOf(gpio.IF.read()), "EM4WU"));
                    if (self.on_em4_reset) |reset_handler| reset_handler();
                    @panic("unhandled EM4 reset");
                }
                self.step();
            }
            @panic("EM4 has no enabled wake source");
        }
    }
};
