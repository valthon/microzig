const Bus = @import("power_bus.zig").Bus;
const mz = @import("microzig");
const hal = @import("../hal.zig");
pub const reset_cause_bits = @import("reset_causes.zig").decode;
const voltage_limits = @import("voltage_limits.zig");
const p = mz.chip.peripherals;

pub const Supply = enum { external_dvdd, dcdc };
pub const reset_deadline_us = 1000;
pub const scale_up_us = 32;
pub const scale_down_us = 172;
// RM §1.2 calls for writing reserved bits at their reset values. For the
// fields listed as reserved in §12.5.15, use the device header's reset word.
pub const reset_control_mask = hal.field_mask(&p.EMU.RSTCTRL, &.{
    "WDOG0RMODE", "SYSRMODE", "LOCKUPRMODE", "AVDDBODRMODE", "IOVDD0BODRMODE", "DECBODRMODE",
});
pub const reset_control_word = 0x60002 | @as(u32, @bitCast(hal.register_value(&p.EMU.RSTCTRL, .{
    .WDOG0RMODE = .ENABLED,
    .SYSRMODE = .ENABLED,
    .DECBODRMODE = .ENABLED,
})));

// RM §12.5.11: EM23VSCALE resets to VSCALE2 and the other fields to zero.
pub const control_defaults = hal.register_value(&p.EMU.CTRL, .{ .EM23VSCALE = .VSCALE2 });

// Cortex-M33 Technical Reference Manual, AIRCR register (VECTKEY).
const aircr_write_key = 0x05fa;
const voltage_done = hal.field_mask(&p.EMU.IF, &.{"VSCALEDONE"});

pub var reset_cause: u32 = 0;

pub fn read_reset_cause() u32 {
    return p.EMU.RSTCAUSE.raw | hal.security.secure_alias(&p.EMU.RSTCAUSE).raw;
}

pub fn ensure_reset(cause: u32) void {
    if (reset_cause_bits(cause) != 0) return;
    p.EMU.LOCK.write(.{ .LOCKKEY = .UNLOCK });
    hal.security.secure_alias(&p.EMU.LOCK).write(.{ .LOCKKEY = .UNLOCK });
    hal.write_alias_bits(&p.EMU.RSTCTRL, .set, &.{"SYSRMODE"});
    hal.write_alias_bits(hal.security.secure_alias(&p.EMU.RSTCTRL), .set, &.{"SYSRMODE"});
    request_reset();
}

pub fn request_reset() noreturn {
    const aircr = &mz.cpu.peripherals.scb.AIRCR;
    asm volatile ("dsb" ::: .{ .memory = true });
    aircr.write(hal.register_value(aircr, .{ .VECTKEY = aircr_write_key, .SYSRESETREQ = 1 }));
    asm volatile ("dsb" ::: .{ .memory = true });
    // Software limit. RM §12.3.11 gives no SYSRESETREQ latency.
    const deadline = hal.clocks.deadline(reset_deadline_us, 78);
    for (0..deadline.budget) |_| {
        if (deadline.expired()) break;
    }
    @panic("System reset request timed out");
}

pub fn init_voltage() void {
    p.EMU.LOCK.write(.{ .LOCKKEY = .UNLOCK });
    if (p.EMU.STATUS.read().VSCALE != .VSCALE2) set_voltage(.high);
}

pub const Voltage = enum { low, high };

fn low_voltage_clock_rate(source: anytype) ?u32 {
    return switch (source) {
        .FSRCO => 21_200_000, // DS Table 4.28 maximum.
        .HFXO => hal.board_options.hfxo_hz,
        // The live rate of other mux sources cannot be inferred from the
        // board's clock plan. In particular, HFRCODPLL can overshoot.
        else => null,
    };
}

pub fn set_voltage(voltage: Voltage) void {
    const cs = mz.interrupt.enter_critical_section();
    defer cs.leave();

    if (voltage == .low) {
        if (!rules.allows_low_voltage(hal.options.low_power != null, hal.options.radio != null))
            @panic("VSCALE1 requires an image without low_power or radio");
        const cmu = p.CMU;
        const sysclk = low_voltage_clock_rate(cmu.SYSCLKCTRL.read().CLKSEL);
        const em01a = low_voltage_clock_rate(cmu.EM01GRPACLKCTRL.read().CLKSEL);
        const em01c = low_voltage_clock_rate(cmu.EM01GRPCCLKCTRL.read().CLKSEL);
        const flash_has_wait_state = p.MSC.READCTRL.read().MODE != .WS0;
        if (!voltage_limits.allows_low(sysclk, em01a, em01c, flash_has_wait_state))
            @panic("Cannot lower to VSCALE1: check SYSCLK, EM01 clocks and flash wait states");
    }

    // DS Table 4.12 gives typical ramp times. Allow eight times those
    // times at up to 40 MHz when lowering, or 22 MHz at startup.
    const attempts: u32 = 8 * (if (voltage == .high) 22 * @as(u32, scale_up_us) else 40 * scale_down_us);
    const command = switch (voltage) {
        .high => comptime hal.field_mask(&p.EMU.CMD, &.{"EM01VSCALE2"}),
        .low => comptime hal.field_mask(&p.EMU.CMD, &.{"EM01VSCALE1"}),
    };
    var remaining = attempts;
    const done = asm volatile (
        \\ str %[flag], [%[clear]]
        \\ str %[command], [%[cmd]]
        \\ 1:
        \\ ldr %[status], [%[flags]]
        \\ tst %[status], %[flag]
        \\ bne 2f
        \\ subs %[left], #1
        \\ bne 1b
        \\ 2:
        : [status] "=&r" (-> u32),
          [left] "+&r" (remaining),
        : [flag] "r" (voltage_done),
          [clear] "r" (@intFromPtr(&p.EMU.IF) + @backingInt(hal.RegisterAlias.clear)),
          [cmd] "r" (&p.EMU.CMD),
          [command] "r" (command),
          [flags] "r" (&p.EMU.IF),
        : .{ .memory = true, .apsr = true });
    if (done & voltage_done == 0) @panic("Voltage scaling timed out");
}

pub fn init(cause: u32, em2_debug: bool, comptime supply: Supply) void {
    reset_cause = cause;
    if (hal.options.low_power != null) read_em4_wake(cause);
    const cmd = &p.EMU.CMD;
    Bus.write(cmd, hal.register_value(cmd, .{ .RSTCAUSECLR = 1 }));
    var ctrl = control_defaults;
    if (hal.options.low_power != null) ctrl.EM23VSCALE = .VSCALE0;
    ctrl.EM2DBGEN = @fromBackingInt(@intFromBool(em2_debug));
    Bus.write(&p.EMU.CTRL, ctrl);
    Bus.write_raw(&p.EMU.RSTCTRL, reset_control_word);
    if (supply != .external_dvdd) @compileError("EFR32MG24 DC-DC converter is not supported yet");
}

const std = @import("std");
const rules = @import("power_rules.zig");
const sequence = @import("power_sequence.zig");
const irq = mz.cpu.interrupt;
const core = mz.cpu.peripherals;
const gpio = p.GPIO;
const rtc = p.SYSRTC0;

pub const Mode = rules.Mode;
pub const Depth = rules.Depth;
pub const Reason = rules.Reason;
pub const max_overrun_us = rules.max_overrun_us;
pub const min_deep_us = rules.min_deep_us;
pub const min_light_us = rules.min_light_us;
pub var last_restore_us: u32 = 0;
var restore_trial_stamp: ?u64 = null;
pub const Level = enum { low, high };
pub const Pull = enum { none, up, down };

pub const WakePin = struct {
    pin: hal.gpio.Pin,
    level: Level,
    pull: Pull = .none,
    em4: bool = false,
};

pub const Options = struct {
    wake_pins: []const WakePin = &.{},
    /// Longer than one refused try of a host tool, up to 5.4 s with probe-rs.
    /// So a loop of tries always gets in after one reset.
    debug_window_ms: u32 = 8000,
    allow_unreachable: bool = false,
};

pub const HeldBy = sequence.HeldBy;
pub const Slept = sequence.Slept;

const wake_pins = if (hal.options.low_power) |options| options.wake_pins else &.{};

fn assign_routes() [wake_pins.len]rules.WakeAssignment {
    var used: u16 = 0;
    var assignments: [wake_pins.len]rules.WakeAssignment = undefined;
    for (hal.options.claims) |entry| {
        for (entry.resources) |resource| {
            if (resource == .exti_line) used |= @as(u16, 1) << resource.exti_line;
        }
    }
    for (wake_pins, &assignments) |wake, *route| {
        wake.pin.validate();
        route.* = rules.assign_wake_pin(@backingInt(wake.pin.port), wake.pin.index, wake.em4, &used) catch |err|
            @compileError("Cannot assign a low_power wake pin: " ++ @errorName(err));
    }
    return assignments;
}

const routes = assign_routes();

pub fn validate_interrupts(comptime vectors: anytype) void {
    inline for (.{ "SYSRTC_APP", "LFXO", "TIMER1" }) |name| {
        if (@field(vectors, name) != null)
            @compileError("Interrupt " ++ name ++ " belongs to low_power");
    }
}

pub fn claim() hal.ownership.Claim {
    const options = hal.options.low_power.?;
    comptime for (std.enums.values(hal.ownership.Peripheral)) |instance| {
        _ = rules.rule(instance);
    };
    if (hal.options.time_base != .timer1) @compileError("low_power requires the TIMER1 time base");
    if ((hal.options.low_frequency orelse hal.board_options.low_frequency) != .lfxo)
        @compileError("low_power requires low_frequency = .lfxo");
    if (options.debug_window_ms < 100 and !options.allow_unreachable)
        @compileError("low_power debug_window_ms must be at least 100 without allow_unreachable");
    comptime var resources: []const hal.ownership.Resource = &.{
        .{ .peripheral = .SYSRTC0 }, .{ .peripheral = .LFXO }, .{ .peripheral = .BURTC }, .{ .peripheral = .BURAM },
    };
    inline for (wake_pins, routes) |wake, route| {
        resources = resources ++ &[_]hal.ownership.Resource{.{ .pin = wake.pin }};
        if (route.route == .exti)
            resources = resources ++ &[_]hal.ownership.Resource{.{ .exti_line = route.route.exti }};
    }
    return .{ .owner = "low_power", .resources = resources };
}

pub fn init_sleep() void {
    inline for (wake_pins) |wake| {
        wake.pin.filtered_input(switch (wake.pull) {
            .up => .up,
            .down => .down,
            .none => null,
        });
    }
}

fn in_foreground() bool {
    return Bus.foreground();
}

fn interrupt_bit(comptime line: mz.cpu.Interrupt, bank: usize) u32 {
    const number = @backingInt(line);
    if (number / 32 != bank) return 0;
    return @as(u32, 1) << @as(u5, @intCast(number % 32));
}

fn interrupt_pending(comptime exclude_alarm: bool) bool {
    const system = Bus.read(&core.scb.ICSR);
    if (system.PENDSTSET != 0 or system.PENDSVSET != 0) return true;
    for (0..3) |bank| {
        const skip = if (exclude_alarm) interrupt_bit(.TIMER1, bank) else 0;
        if (Bus.read(&core.nvic.ISER[bank]) & Bus.read(&core.nvic.ISPR[bank]) & ~skip != 0) return true;
    }
    return exclude_alarm and sequence.timer_interrupt(false, hal.time.application_interrupt_pending());
}

const EntryChecks = struct {
    pub fn foreground(_: EntryChecks) bool {
        return in_foreground();
    }

    pub fn radio_initialized(_: EntryChecks) bool {
        return radio_on();
    }
};

fn has_se() bool {
    return hal.ownership.claimed(hal.claims, .SEMAILBOX);
}

fn se_quiet() bool {
    if (comptime !has_se()) return true;
    return hal.se.settle_until(hal.clocks.cpu_deadline(0)) catch false;
}

fn radio_on() bool {
    if (comptime hal.options.radio == null) return false;
    return hal.radio.is_initialized();
}

const IdleRegisters = struct {
    fn gate(comptime instance: hal.ownership.Peripheral) hal.clocks.Gate {
        return switch (instance) {
            .USART0 => .usart0,
            .EUSART0 => .eusart0,
            .EUSART1 => .eusart1,
            .TIMER0 => .timer0,
            .TIMER2 => .timer2,
            .TIMER3 => .timer3,
            .TIMER4 => .timer4,
            else => unreachable,
        };
    }

    pub fn clocked(_: IdleRegisters, comptime instance: hal.ownership.Peripheral) bool {
        return hal.clocks.gate_enabled(gate(instance));
    }

    pub fn ring_queued(_: IdleRegisters, comptime instance: hal.ownership.Peripheral) bool {
        return hal.uart_buffered.tx_queued(@field(hal.uart_buffered.Instance, @tagName(gate(instance))));
    }

    pub fn serial_status(_: IdleRegisters, comptime instance: hal.ownership.Peripheral) sequence.Transmitter {
        const status = Bus.read(&@field(p, @tagName(instance)).STATUS);
        return .{
            .enabled = @backingInt(status.TXENS) != 0,
            .idle = @backingInt(status.TXIDLE) != 0,
            .queued = if (instance == .USART0) @backingInt(status.TXBUFCNT) else @backingInt(status.TXFCNT),
        };
    }

    pub fn timer_running(_: IdleRegisters, comptime instance: hal.ownership.Peripheral) bool {
        return @backingInt(Bus.read(&@field(p, @tagName(instance)).STATUS).RUNNING) != 0;
    }

    pub fn aes_quiet(_: IdleRegisters) bool {
        return hal.radioaes.quiet();
    }
};

fn busy_peripheral(se_is_quiet: bool) ?hal.ownership.Peripheral {
    inline for (std.enums.values(hal.ownership.Peripheral)) |instance| {
        if (comptime hal.ownership.claimed(hal.claims, instance)) {
            if (sequence.peripheral_busy(IdleRegisters{}, instance, se_is_quiet)) return instance;
        }
    }
    return null;
}

const PinMasks = struct { rising: u32 = 0, falling: u32 = 0, em4: u32 = 0, em4_high: u32 = 0 };

fn pin_masks() PinMasks {
    var masks: PinMasks = .{};
    for (wake_pins, routes) |wake, route| {
        switch (route.route) {
            .exti => |line| {
                const bit = @as(u32, 1) << line;
                if (wake.level == .high) masks.rising |= bit else masks.falling |= bit;
            },
            .em4 => |line| {
                const bit = @as(u32, 1) << line;
                masks.em4 |= bit;
                if (wake.level == .high) masks.em4_high |= bit;
            },
        }
    }
    return masks;
}

const pins = pin_masks();
const wake_flag_shift = @bitOffsetOf(@TypeOf(Bus.read(&gpio.IF)), "EM4WU");
const wake_enable_shift = @bitOffsetOf(@TypeOf(Bus.read(&gpio.EM4WUEN)), "EM4WUEN");
const wake_polarity_shift = @bitOffsetOf(@TypeOf(Bus.read(&gpio.EM4WUPOL)), "EM4WUPOL");
const pin_flags = pins.rising | pins.falling | (pins.em4 << wake_flag_shift);

fn route_exti(comptime pin: hal.gpio.Pin, comptime line: u4) void {
    const port_reg = if (line < 8) &gpio.EXTIPSELL else &gpio.EXTIPSELH;
    const pin_reg = if (line < 8) &gpio.EXTIPINSELL else &gpio.EXTIPINSELH;
    const port_field = comptime std.fmt.comptimePrint("EXTIPSEL{d}", .{line % 8});
    const pin_field = comptime std.fmt.comptimePrint("EXTIPINSEL{d}", .{line % 8});
    Bus.modify_one(port_reg, port_field, @fromBackingInt(@backingInt(pin.port)));
    Bus.modify_one(pin_reg, pin_field, @fromBackingInt(@as(u2, @truncate(pin.index))));
}

fn detect_pins() void {
    const mask = sequence.borrowed_sources(pin_flags, Bus.read_raw(&gpio.IEN));
    const em4 = (mask >> wake_flag_shift) & pins.em4;
    Bus.alias(&gpio.EXTIRISE, .clear, mask & (pins.rising | pins.falling));
    Bus.alias(&gpio.EXTIFALL, .clear, mask & (pins.rising | pins.falling));
    Bus.alias(&gpio.EM4WUEN, .clear, em4 << wake_enable_shift);
    inline for (wake_pins, routes) |wake, route| {
        if (route.route == .exti and mask & (@as(u32, 1) << route.route.exti) != 0)
            route_exti(wake.pin, route.route.exti);
    }
    Bus.alias(&gpio.EM4WUPOL, .clear, (em4 & ~pins.em4_high) << wake_polarity_shift);
    Bus.alias(&gpio.EM4WUPOL, .set, (em4 & pins.em4_high) << wake_polarity_shift);
    Bus.alias(&gpio.EXTIRISE, .set, mask & pins.rising);
    Bus.alias(&gpio.EXTIFALL, .set, mask & pins.falling);
    Bus.alias(&gpio.EM4WUEN, .set, em4 << wake_enable_shift);
    Bus.alias(&gpio.IF, .clear, mask);
}

fn stop_detecting_pins() void {
    const cs = Bus.mask();
    defer cs.leave();
    const mask = sequence.borrowed_sources(pin_flags, Bus.read_raw(&gpio.IEN));
    Bus.alias(&gpio.EXTIRISE, .clear, mask & pins.rising);
    Bus.alias(&gpio.EXTIFALL, .clear, mask & pins.falling);
    Bus.alias(&gpio.EM4WUEN, .clear, ((mask >> wake_flag_shift) & pins.em4) << wake_enable_shift);
    Bus.alias(&gpio.IF, .clear, mask);
}

fn read_pin(comptime pin: hal.gpio.Pin) bool {
    const name = comptime std.fmt.comptimePrint("P{d}", .{@backingInt(pin.port)});
    return @backingInt(Bus.read(&@field(gpio.*, name).DIN).DIN) & (@as(u32, 1) << pin.index) != 0;
}

const PinInput = struct {
    selected: enum { sleep, em4 },

    pub fn flags(self: PinInput) bool {
        const mask = switch (self.selected) {
            .sleep => pin_flags,
            .em4 => em4_pins.enable << wake_flag_shift,
        };
        return Bus.read_raw(&gpio.IF) & mask != 0;
    }

    pub fn levels(self: PinInput) bool {
        inline for (wake_pins) |wake| {
            if ((self.selected == .sleep or wake.em4) and read_pin(wake.pin) == (wake.level == .high)) return true;
        }
        return false;
    }
};

fn pin_active() bool {
    return sequence.wake_pin_active(PinInput{ .selected = .sleep });
}

const PinInterruptRegisters = struct {
    pub fn enabled(_: PinInterruptRegisters, comptime parity: sequence.Parity) bool {
        return Bus.enabled(if (parity == .even) .GPIO_EVEN else .GPIO_ODD);
    }

    pub fn enable(_: PinInterruptRegisters, comptime parity: sequence.Parity) void {
        Bus.enable(if (parity == .even) .GPIO_EVEN else .GPIO_ODD);
    }

    pub fn disable(_: PinInterruptRegisters, comptime parity: sequence.Parity) void {
        Bus.disable(if (parity == .even) .GPIO_EVEN else .GPIO_ODD);
    }

    pub fn clear_pending(_: PinInterruptRegisters, comptime parity: sequence.Parity) void {
        Bus.clear_pending(if (parity == .even) .GPIO_EVEN else .GPIO_ODD);
    }

    pub fn source_flags(_: PinInterruptRegisters) u32 {
        return Bus.read_raw(&gpio.IF);
    }

    pub fn source_enables(_: PinInterruptRegisters) u32 {
        return Bus.read_raw(&gpio.IEN);
    }

    pub fn enable_sources(_: PinInterruptRegisters, mask: u32) void {
        Bus.alias(&gpio.IEN, .set, mask);
    }

    pub fn disable_sources(_: PinInterruptRegisters, mask: u32) void {
        Bus.alias(&gpio.IEN, .clear, mask);
    }

    pub fn dsb(_: PinInterruptRegisters) void {
        Bus.dsb();
    }

    pub fn clear_flags(_: PinInterruptRegisters, mask: u32) void {
        Bus.alias(&gpio.IF, .clear, mask);
    }
};

fn WakeInterrupt(comptime source: enum { lfxo, sysrtc }) type {
    const enable_register = if (source == .lfxo) &p.LFXO.IEN else &rtc.GRP0_IEN;
    const flag_register = if (source == .lfxo) &p.LFXO.IF else &rtc.GRP0_IF;
    const field = if (source == .lfxo) "RDY" else "CMP0";
    const line: mz.cpu.Interrupt = if (source == .lfxo) .LFXO else .SYSRTC_APP;
    return struct {
        const Self = @This();

        pub fn set_source(_: Self) void {
            Bus.alias_bits(enable_register, .set, &.{field});
        }

        pub fn clear_source(_: Self) void {
            Bus.alias_bits(enable_register, .clear, &.{field});
        }

        pub fn clear_flag(_: Self) void {
            Bus.alias_bits(flag_register, .clear, &.{field});
        }

        pub fn set_line(_: Self) void {
            Bus.enable(line);
        }

        pub fn clear_line(_: Self) void {
            Bus.disable(line);
        }

        pub fn clear_pending_line(_: Self) void {
            Bus.clear_pending(line);
        }

        pub fn dsb(_: Self) void {
            Bus.dsb();
        }
    };
}

const Hardware = struct {
    restore_start: u32 = 0,

    pub fn foreground(_: *Hardware) bool {
        return in_foreground();
    }

    pub fn prepare_alarm(_: *Hardware) void {
        hal.time.ensure_alarm();
    }

    pub fn secure_quiet(_: *Hardware) bool {
        return se_quiet();
    }

    pub fn radio_initialized(_: *Hardware) bool {
        return radio_on();
    }

    pub fn debug_until(_: *Hardware) u64 {
        return rules.debug_window_us(reset_cause, hal.options.low_power.?.debug_window_ms);
    }

    pub fn application_pending(_: *Hardware) bool {
        return interrupt_pending(true);
    }

    pub fn has_pins() bool {
        return wake_pins.len != 0;
    }

    pub fn pin_mask(_: *Hardware) u32 {
        return pin_flags;
    }

    pub fn gpio_interrupts(_: *Hardware) PinInterruptRegisters {
        return .{};
    }

    pub fn begin_pin_detection(_: *Hardware) void {
        detect_pins();
    }

    pub fn end_pin_detection(_: *Hardware) void {
        stop_detecting_pins();
    }

    pub fn pins_active(_: *Hardware) bool {
        return pin_active();
    }

    pub fn pin_levels(_: *Hardware) bool {
        return (PinInput{ .selected = .sleep }).levels();
    }

    pub fn busy(_: *Hardware, quiet: bool) ?hal.ownership.Peripheral {
        return busy_peripheral(quiet);
    }

    pub fn sleep_deep(self: *Hardware, until: u64) error{ClockStopped}!bool {
        return deep_part(self, until);
    }

    pub fn has_em4_pins(_: *Hardware) bool {
        return em4_pins.enable != 0;
    }

    pub fn enable_burtc(_: *Hardware) void {
        hal.clocks.enable(.burtc);
    }

    pub fn io_barrier(_: *Hardware) void {
        hal.clocks.gate_barrier();
    }

    pub fn burtc_enabled(_: *Hardware) bool {
        return (Burtc{}).enabled();
    }

    pub fn lfxo_retry_start(_: *Hardware) u64 {
        return lfxo_retry_at;
    }

    pub const lfxo_limit_us = hal.clocks.lfxo_limit_us;

    pub fn em4_pin_interrupt_enabled(_: *Hardware) bool {
        return Bus.read_raw(&gpio.IEN) & (em4_pins.enable << wake_flag_shift) != 0;
    }

    pub fn debugger_enabled(_: *Hardware) bool {
        return Bus.read(&core.dcb.DHCSR).C_DEBUGEN != 0;
    }

    pub fn em4_pin_active(_: *Hardware) bool {
        return em4_levels_active();
    }

    pub fn em4_transaction(_: *Hardware) Em4Transaction {
        return .{ .sysclk = Bus.read(&p.CMU.SYSCLKCTRL), .lfxo = Bus.read(&p.LFXO.CTRL) };
    }

    pub inline fn mask(_: *Hardware) Bus.CriticalSection {
        return Bus.mask();
    }

    pub fn arm_light(_: *Hardware, until: u64) bool {
        // A distant deadline gets an early look, rather than an ambiguous
        // compare at the same counter value.
        return hal.time.arm_alarm(@min(until, hal.time.get_time_since_boot() + 0x7fff_ffff));
    }

    pub fn disarm_light(_: *Hardware) void {
        hal.time.disarm_alarm();
    }

    pub fn now(_: *Hardware) u64 {
        return hal.time.get_time_since_boot();
    }

    pub fn arm_lfxo(_: *Hardware) void {
        if (hal.options.low_power == null) return;
        sequence.arm_owned(WakeInterrupt(.lfxo){});
    }

    pub fn disarm_lfxo(_: *Hardware) void {
        if (hal.options.low_power == null) return;
        sequence.disarm_owned(WakeInterrupt(.lfxo){});
    }

    pub fn lfxo_ready(_: *Hardware) bool {
        return hal.clocks.low_frequency_ready();
    }

    pub inline fn set_deep(_: *Hardware, deep: bool) void {
        Bus.modify(&core.scb.SCR, .{ .SLEEPDEEP = @intFromBool(deep) });
    }

    pub inline fn before_wait(_: *Hardware) void {
        Bus.dsb();
    }

    pub inline fn wfi(_: *Hardware) void {
        Bus.wfi();
    }

    pub inline fn after_wait(_: *Hardware) void {
        Bus.isb();
    }

    pub fn wait_compare(_: *Hardware, limit: hal.clocks.Deadline) bool {
        return hal.clocks.wait_bits(&rtc.GRP0_SYNCBUSY, &.{"CMP0VALUE"}, false, limit);
    }

    pub fn write_compare(_: *Hardware, value: u32) void {
        Bus.write_raw(&rtc.GRP0_CMP0VALUE, value);
    }

    pub fn clear_compare(_: *Hardware) void {
        Bus.alias_bits(&rtc.GRP0_IF, .clear, &.{"CMP0"});
    }

    pub fn enable_compare(_: *Hardware) void {
        sequence.arm_owned(WakeInterrupt(.sysrtc){});
    }

    pub fn disable_compare(_: *Hardware) void {
        sequence.disarm_owned(WakeInterrupt(.sysrtc){});
    }

    pub fn counter(_: *Hardware) u32 {
        return Bus.read_raw(&rtc.CNT);
    }

    fn tick_after(self: *Hardware, previous: u32, limit: hal.clocks.Deadline) ?u32 {
        for (0..limit.budget) |_| {
            const current = self.counter();
            if (current != previous) return current;
            if (limit.expired()) break;
        }
        return null;
    }

    pub fn await_tick(self: *Hardware) ?u32 {
        return self.tick_after(self.counter(), hal.clocks.cpu_deadline(1000));
    }

    pub fn stop_time(_: *Hardware) u64 {
        return hal.time.stop();
    }

    pub fn suspend_clocks(_: *Hardware) void {
        hal.clocks.suspend_high_frequency();
    }

    pub fn clear_em2_wake(_: *Hardware) void {
        Bus.alias_bits(&p.EMU.IF, .clear, &.{"EM23WAKEUP"});
    }

    pub fn resume_clocks(self: *Hardware) void {
        self.restore_start = self.counter();
        hal.clocks.resume_high_frequency();
    }

    pub fn restore_time(self: *Hardware, stamp: u64, first_edge: u32) void {
        const limit = hal.clocks.cpu_deadline(1000);
        for (0..limit.budget) |_| {
            const current = self.counter();
            const next = current +% 1;
            hal.time.prepare_restore(restore_trial_stamp orelse stamp + rules.elapsed_us(first_edge, next));
            const edge = self.tick_after(current, limit) orelse break;
            if (edge == next) {
                restore_trial_stamp = null;
                hal.time.restore();
                last_restore_us = @intCast(rules.elapsed_us(self.restore_start, edge));
                return;
            }
            if (limit.expired()) break;
        }
        hal.clocks.select_fsrco_for_panic();
        @panic("SYSRTC restore tick timed out");
    }
};

var rtc_start_sent: bool = false;
var rtc_compare_enabled: bool = false;

fn start_sysrtc(limit: hal.clocks.Deadline) bool {
    if (!rtc_start_sent) {
        if (Bus.read_raw(&rtc.EN) & hal.field_mask(&rtc.EN, &.{"EN"}) == 0) {
            Bus.write_raw(&rtc.CFG, 0);
            Bus.write(&rtc.EN, hal.register_value(&rtc.EN, .{ .EN = 1 }));
        }
        Bus.write(&rtc.CMD, hal.register_value(&rtc.CMD, .{ .START = 1 }));
        rtc_start_sent = true;
    }
    if (!hal.clocks.wait_bits(&rtc.STATUS, &.{"RUNNING"}, true, limit)) return false;
    if (!hal.clocks.wait_bits(&rtc.GRP0_SYNCBUSY, &.{"CTRL"}, false, limit)) return false;
    if (!rtc_compare_enabled) {
        Bus.alias_bits(&rtc.GRP0_CTRL, .set, &.{"CMP0EN"});
        rtc_compare_enabled = true;
    }
    return hal.clocks.wait_bits(&rtc.GRP0_SYNCBUSY, &.{"CTRL"}, false, limit);
}

fn deep_part(hw: *Hardware, until: u64) error{ClockStopped}!bool {
    const limit = hal.clocks.cpu_deadline(2000);
    if (!start_sysrtc(limit)) return error.ClockStopped;
    const target = rules.wake_tick(hw.counter(), until -| hw.now());
    if (!try sequence.arm_sysrtc(hw, target, limit)) return false;
    defer hw.disable_compare();
    if (!try sequence.deep(hw, target)) return false;
    return Bus.read_raw(&p.EMU.IF) & hal.field_mask(&p.EMU.IF, &.{"EM23WAKEUP"}) != 0;
}

/// Sleeps until `until`, a wake pin or an interrupt. `guard.ready()` is asked
/// with interrupts masked. An interrupt ends the call for certain only if its
/// handler makes the guard ready.
pub fn sleep(comptime mode: Mode, until: ?u64, guard: anytype) error{NotForeground}!Slept {
    if (hal.options.time_base != .timer1) @compileError("power.sleep requires the TIMER1 time base");
    if (mode == .em2 and hal.options.low_power == null) @compileError("EM2 requires low_power");
    var hw: Hardware = .{};
    return sequence.sleep(&hw, mode, until, guard);
}

const burtc = p.BURTC;
const em4_reset = hal.field_mask(&p.EMU.RSTCAUSE, &.{"EM4"});

pub const Em4Wake = struct {
    timed: bool,
    pins: u32,
};

pub const Em4Options = struct { after_us: ?u64 = null };
pub const Em4Error = sequence.Em4Error;

const Em4Masks = struct { enable: u32 = 0, high: u32 = 0 };
fn em4_masks() Em4Masks {
    var masks: Em4Masks = .{};
    for (wake_pins, routes) |wake, route| {
        if (route.em4) |line| {
            const bit = @as(u32, 1) << line;
            masks.enable |= bit;
            if (wake.level == .high) masks.high |= bit;
        }
    }
    return masks;
}
const em4_pins = em4_masks();

var wake_from_em4: ?Em4Wake = null;
var lfxo_retry_at: u64 = 0;

fn read_em4_wake(cause: u32) void {
    if (cause & em4_reset == 0) return;
    hal.clocks.enable(.burtc);
    hal.clocks.gate_barrier();
    wake_from_em4 = .{
        .timed = Bus.read_raw(&burtc.IF) & hal.field_mask(&burtc.IF, &.{"COMP"}) != 0,
        .pins = (Bus.read_raw(&gpio.IF) >> wake_flag_shift) & em4_pins.enable,
    };
}

pub fn em4_wake() ?Em4Wake {
    return if (hal.options.low_power != null) wake_from_em4 else null;
}

fn em4_levels_active() bool {
    inline for (wake_pins) |wake| {
        if (wake.em4 and read_pin(wake.pin) == (wake.level == .high)) return true;
    }
    return false;
}

const Burtc = struct {
    pub fn clear_wake(_: Burtc) void {
        Bus.write_raw(&burtc.EM4WUEN, 0);
    }

    pub fn unlock(_: Burtc) void {
        Bus.write(&burtc.LOCK, .{ .LOCKKEY = .UNLOCK });
    }

    pub fn disable_interrupts(_: Burtc) void {
        Bus.write_raw(&burtc.IEN, 0);
    }

    pub fn enabled(_: Burtc) bool {
        return Bus.read_raw(&burtc.EN) & hal.field_mask(&burtc.EN, &.{"EN"}) != 0;
    }

    pub fn wait_sync(_: Burtc, limit: hal.clocks.Deadline) bool {
        const fields = &.{ "START", "STOP", "CNT", "PRECNT", "COMP" };
        return hal.clocks.wait_bits(&burtc.SYNCBUSY, fields, false, limit);
    }

    pub fn stop(_: Burtc) void {
        Bus.write(&burtc.CMD, hal.register_value(&burtc.CMD, .{ .STOP = 1 }));
    }

    pub fn disable(_: Burtc) void {
        Bus.write_raw(&burtc.EN, 0);
    }

    pub fn wait_disabled(_: Burtc, limit: hal.clocks.Deadline) bool {
        return hal.clocks.wait_bits(&burtc.EN, &.{"DISABLING"}, false, limit);
    }

    pub fn select_lfxo(_: Burtc) void {
        Bus.write(&p.CMU.EM4GRPACLKCTRL, .{ .CLKSEL = .LFXO });
    }

    pub fn configure(_: Burtc) void {
        Bus.write(&burtc.CFG, hal.register_value(&burtc.CFG, .{ .CNTPRESC = .DIV32 }));
    }

    pub fn enable(_: Burtc) void {
        Bus.write(&burtc.EN, hal.register_value(&burtc.EN, .{ .EN = 1 }));
    }

    pub fn write_counters(_: Burtc, count: u32) void {
        Bus.write_raw(&burtc.CNT, 0);
        Bus.write_raw(&burtc.PRECNT, 0);
        Bus.write_raw(&burtc.COMP, count);
    }

    pub fn clear_flags(_: Burtc) void {
        Bus.alias_bits(&burtc.IF, .clear, &.{ "OF", "COMP" });
    }

    pub fn enable_wake(_: Burtc) void {
        Bus.write(&burtc.EM4WUEN, hal.register_value(&burtc.EM4WUEN, .{ .COMPEM4WUEN = 1 }));
    }

    pub fn start(_: Burtc) void {
        Bus.write(&burtc.CMD, hal.register_value(&burtc.CMD, .{ .START = 1 }));
    }

    pub fn wait_running(_: Burtc, limit: hal.clocks.Deadline) bool {
        return hal.clocks.wait_bits(&burtc.STATUS, &.{"RUNNING"}, true, limit);
    }

    pub fn write_entry(_: Burtc, comptime mode: sequence.PadMode, value: u2) void {
        Bus.write(&p.EMU.EM4CTRL, hal.register_value(&p.EMU.EM4CTRL, .{ .EM4IORETMODE = switch (mode) {
            .disable => .DISABLE,
            .em4_exit => .EM4EXIT,
            .software_unlatch => .SWUNLATCH,
        }, .EM4ENTRY = value }));
    }
};

pub fn enter_em4(options: Em4Options) Em4Error!noreturn {
    if (hal.options.low_power == null) @compileError("enter_em4 requires low_power");
    var hw: Hardware = .{};
    return sequence.enter_em4(&hw, options.after_us);
}

const Em4Transaction = struct {
    sysclk: @TypeOf(Bus.read(&p.CMU.SYSCLKCTRL)),
    lfxo: @TypeOf(Bus.read(&p.LFXO.CTRL)),

    pub fn prepare_timer(_: Em4Transaction, target: ?u32) error{ClockStopped}!void {
        try sequence.prepare_burtc(Burtc{}, target, hal.clocks.cpu_deadline(5000));
    }

    pub fn arm_pins(_: Em4Transaction) bool {
        Bus.alias(&gpio.EM4WUEN, .clear, em4_pins.enable << wake_enable_shift);
        Bus.alias(&gpio.EM4WUPOL, .clear, (em4_pins.enable & ~em4_pins.high) << wake_polarity_shift);
        Bus.alias(&gpio.EM4WUPOL, .set, em4_pins.high << wake_polarity_shift);
        Bus.alias(&gpio.EM4WUEN, .set, em4_pins.enable << wake_enable_shift);
        Bus.alias(&gpio.IF, .clear, em4_pins.enable << wake_flag_shift);
        return !sequence.wake_pin_active(PinInput{ .selected = .em4 });
    }

    pub fn select_safe_clock(_: Em4Transaction, timed: bool) void {
        hal.clocks.select_fsrco();
        if (!timed) Bus.alias_bits(&p.LFXO.CTRL, .clear, &.{"FORCEEN"});
    }

    pub fn timer_live(_: Em4Transaction, counts: u32) bool {
        const matched = Bus.read_raw(&burtc.IF) & hal.field_mask(&burtc.IF, &.{"COMP"}) != 0;
        return rules.burtc_target_live(Bus.read_raw(&burtc.CNT), counts, matched);
    }

    pub fn enter(_: Em4Transaction) void {
        const until = hal.time.get_time_since_boot() + 1000;
        const armed = hal.time.arm_alarm(until);
        defer if (armed) hal.time.disarm_alarm();
        sequence.em4_entry(Burtc{});
        var hw: Hardware = .{};
        for (0..hal.clocks.deadline(1000, 22).budget) |_| {
            if ((armed and hal.time.alarm_pending()) or hal.time.get_time_since_boot() >= until) break;
            if (armed) sequence.wait_for_interrupt(&hw, false);
        }
    }

    pub fn withdraw(self: Em4Transaction) void {
        (Burtc{}).clear_wake();
        Bus.alias(&gpio.EM4WUEN, .clear, em4_pins.enable << wake_enable_shift);
        Bus.write_raw(&p.EMU.EM4CTRL, 0);
        Bus.write(&p.LFXO.CTRL, self.lfxo);
        Bus.write(&p.CMU.SYSCLKCTRL, self.sysclk);
        Bus.dsb();
        Bus.isb();
        lfxo_retry_at = hal.time.get_time_since_boot();
    }
};

pub fn Retained(comptime T: type, comptime version: u8) type {
    if (hal.options.low_power == null) @compileError("Retained requires low_power");
    if (@sizeOf(T) > 120) @compileError("Retained payload exceeds 120 bytes");
    return struct {
        const words = (@sizeOf(T) + 3) / 4;
        const Payload = [words]u32;

        fn open() void {
            std.debug.assert(in_foreground());
            hal.clocks.enable(.buram);
            hal.clocks.gate_barrier();
        }

        pub fn save(value: T) void {
            open();
            var payload: Payload = @splat(0);
            @memcpy(std.mem.asBytes(&payload)[0..@sizeOf(T)], std.mem.asBytes(&value));
            const header = rules.RetainedHeader.init(version, std.mem.asBytes(&payload)[0..@sizeOf(T)]);
            const regs = &p.BURAM.RET;
            Bus.write_raw(&regs[0].REG, 0);
            for (payload, 2..) |word, i| Bus.write_raw(&regs[i].REG, word);
            Bus.write_raw(&regs[1].REG, ~header.checksum);
            Bus.write_raw(&regs[0].REG, header.metadata);
            Bus.write_raw(&regs[1].REG, header.checksum);
        }

        pub fn load() ?T {
            open();
            const regs = &p.BURAM.RET;
            const header: rules.RetainedHeader = .{ .metadata = Bus.read_raw(&regs[0].REG), .checksum = Bus.read_raw(&regs[1].REG) };
            var payload: Payload = undefined;
            for (&payload, 2..) |*word, i| word.* = Bus.read_raw(&regs[i].REG);
            const bytes = std.mem.asBytes(&payload)[0..@sizeOf(T)];
            if (!header.valid(version, bytes)) return null;
            var result: T = undefined;
            @memcpy(std.mem.asBytes(&result), bytes);
            return result;
        }

        pub fn clear() void {
            open();
            Bus.write_raw(&p.BURAM.RET[0].REG, 0);
        }
    };
}

pub fn reset_model_state() void {
    comptime std.debug.assert(@hasDecl(mz, "power_bus"));
    rtc_start_sent = false;
    rtc_compare_enabled = false;
    restore_trial_stamp = null;
    wake_from_em4 = null;
    lfxo_retry_at = 0;
    last_restore_us = 0;
}

pub const selftest = struct {
    /// Independent LFXO stopwatch. The EM4 transaction owns the next reset.
    pub fn start_stopwatch() error{ClockStopped}!void {
        if (!in_foreground() or !hal.clocks.low_frequency_ready()) return error.ClockStopped;
        hal.clocks.enable(.burtc);
        hal.clocks.gate_barrier();
        const io: Burtc = .{};
        defer io.clear_wake();
        try sequence.prepare_burtc(io, std.math.maxInt(u32), hal.clocks.cpu_deadline(5000));
    }

    /// Put the actual TIMER1 restart on a chosen boundary, keeping its clock live until EM2.
    pub fn set_restore_trial(stamp: ?u64) void {
        restore_trial_stamp = stamp;
    }

    pub fn start_interrupt_trial(ticks: u32) error{ClockStopped}!void {
        if (!in_foreground() or !hal.clocks.low_frequency_ready()) return error.ClockStopped;
        hal.clocks.enable(.burtc);
        hal.clocks.gate_barrier();
        const cs = mz.interrupt.enter_critical_section();
        defer cs.leave();
        const io: Burtc = .{};
        defer io.clear_wake();
        try sequence.prepare_burtc(io, ticks, hal.clocks.cpu_deadline(5000));
        hal.write_alias_bits(&burtc.IEN, .set, &.{"COMP"});
        irq.enable(.BURTC);
    }

    pub fn stop_interrupt_trial() void {
        hal.write_alias_bits(&burtc.IEN, .clear, &.{"COMP"});
        hal.write_alias_bits(&burtc.IF, .clear, &.{"COMP"});
        irq.disable(.BURTC);
        irq.clear_pending(.BURTC);
    }

    pub fn stopwatch_ticks() u32 {
        return burtc.CNT.raw;
    }

    pub const StopwatchSample = struct { ticks: u32, us: u64 };

    /// Use the prescaler as the low five bits of the independent count
    /// (RM §16.3.4). Sample at a fresh crystal edge away from its wrap.
    pub fn sample_stopwatch() error{ClockStopped}!StopwatchSample {
        const limit = hal.clocks.cpu_deadline(1000);
        var previous = burtc.PRECNT.raw;
        for (0..limit.budget) |_| {
            if (limit.expired()) break;
            const current = burtc.PRECNT.raw;
            if (current == previous) continue;
            previous = current;
            const fraction = current & 31;
            if (fraction == 0) continue;
            const count = burtc.CNT.raw;
            const us = hal.time.get_time_since_boot();
            if (burtc.PRECNT.raw == current) return .{ .ticks = (count << 5) | fraction, .us = us };
        }
        return error.ClockStopped;
    }

    pub fn preset_sysrtc(counter: u32) error{ClockStopped}!void {
        const cs = mz.interrupt.enter_critical_section();
        defer cs.leave();
        const limit = hal.clocks.cpu_deadline(2000);
        if (!start_sysrtc(limit)) return error.ClockStopped;
        if (!hal.clocks.wait_bits(&rtc.SYNCBUSY, &.{"CNT"}, false, limit)) return error.ClockStopped;
        rtc.CNT.write_raw(counter);
        if (!hal.clocks.wait_bits(&rtc.SYNCBUSY, &.{"CNT"}, false, limit)) return error.ClockStopped;
    }
};
