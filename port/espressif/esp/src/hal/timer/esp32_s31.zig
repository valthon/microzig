//! S31 TIMG general-purpose timers: two groups, two 54-bit timers each.
//! TRM v0.2 §§7.4.1–7.4.4, 7.7; IDF v6.1.1 esp_hal_timg/esp32s31/include/hal/
//! timer_ll.h:92-330 (registers), timg_ll.h:35-75 (bus clock and reset).
//! The RTOS tick and every deadline stay on SYSTIMER; nothing here touches the
//! group watchdog except the flash-boot disable that follows a group reset.
const std = @import("std");
const microzig = @import("microzig");
const shared = @import("shared-registers");
const clocks = @import("../clocks/esp32_s31.zig");
const dma_logic = @import("../gdma/s31.zig");
const logic = @import("s31.zig");
const route = @import("../interrupt_route_s31.zig");
const guard = @import("../primary_guard.zig");
const irq = microzig.cpu.interrupt;
const peripherals = microzig.chip.peripherals;

pub const Timer = logic.Timer;
pub const Mode = logic.Mode;
pub const Phase = logic.Phase;
pub const Outcome = logic.Outcome;
pub const Count = logic.Count;
pub const Completion = logic.Completion;
pub const Alarm = logic.Alarm;
pub const divider_field = logic.divider_field;
pub const tick_hz = logic.tick_hz;
pub const ticks_from_us = logic.ticks_from_us;
pub const target_after = logic.target_after;
pub const elapsed = logic.elapsed;
pub const Error = logic.Error || clocks.LeaseError || error{ ClockUpdateTimeout, UnsupportedRate, InvalidInterrupt, InvalidDeadline };

pub const GroupId = enum { timg0, timg1 };

pub const Config = struct {
    /// Counter clock = 40 MHz XTAL / divider; 2..65536 (TRM §7.4.1).
    divider: u32 = 40,
    /// Counter value loaded by `configure`.
    initial: Count = 0,
};

/// Latch polls one service call spends on a frozen counter's final count.
const final_latch_polls = 1000;
/// Service calls that may fail to latch the final count before the timer faults.
const final_latch_attempts = 16;

const Budget = dma_logic.Budget;
const default_field: u16 = divider_field((Config{}).divider) catch @compileError("default TIMG divider out of range");

fn tick() error{SystimerUnavailable}!u52 {
    return microzig.hal.systimer.unit(0).try_read() catch return error.SystimerUnavailable;
}

/// Stationary caller storage for one timer group. Each timer is claimed,
/// configured and released on its own; a handle may own one or both timers.
/// A supplied interrupt slot must have this type's handler for that timer
/// installed in the application's core-0 vector table.
/// Keep the handle stationary while claimed. The caller must serialize calls
/// across tasks, including calls on different handles for this group.
pub fn Group(comptime id: GroupId) type {
    return struct {
        const Self = @This();
        const regs = switch (id) {
            .timg0 => peripherals.TIMG0,
            .timg1 => peripherals.TIMG1,
        };
        const peripheral: clocks.Peripheral = switch (id) {
            .timg0 => .timg0,
            .timg1 => .timg1,
        };
        const group_prefix = switch (id) {
            .timg0 => "REG_TIMERGRP0_",
            .timg1 => "REG_TIMERGRP1_",
        };
        const clock_register = switch (id) {
            .timg0 => &peripherals.HP_SYS_CLKRST.TIMERGRP0_CTRL0,
            .timg1 => &peripherals.HP_SYS_CLKRST.TIMERGRP1_CTRL0,
        };

        // ISR routing per timer; published by claim after storage is initialized.
        var owners: [2]?*Self = .{ null, null };

        machines: [2]logic.Machine = .{ .{}, .{} },
        leases: [2]clocks.PeripheralLease = .{ .{}, .{} },
        interrupts: [2]?microzig.cpu.Interrupt = .{ null, null },
        previous_priority: [2]irq.Priority = undefined,
        /// HP_SYS_CLKRST source select and gate found at claim, restored at release.
        previous_clock: [2]struct { source: u2, enabled: u1 } = undefined,
        config: [2]Config = .{ .{}, .{} },
        alarm: [2]?Alarm = .{ null, null },
        final_polls: [2]u32 = .{ 0, 0 },
        isr_count: [2]u32 = .{ 0, 0 },
        inhibit_rearm: bool = false,

        fn prefix(comptime timer: Timer) []const u8 {
            return if (timer == .t0) "T0" else "T1";
        }

        fn register(comptime timer: Timer, comptime name: []const u8) @TypeOf(&@field(regs, prefix(timer) ++ name)) {
            return &@field(regs, prefix(timer) ++ name);
        }

        fn int_bit(timer: Timer) u32 {
            return @as(u32, 1) << @backingInt(timer);
        }

        /// Pure encoding accessor; it does not read ownership or hardware.
        pub fn source(timer: Timer) irq.Source {
            return switch (id) {
                .timg0 => if (timer == .t0) .timergrp0_t0 else .timergrp0_t1,
                .timg1 => if (timer == .t0) .timergrp1_t0 else .timergrp1_t1,
            };
        }

        fn owned(self: *Self, timer: Timer) Error!void {
            if (owners[@backingInt(timer)] != self) return error.Unavailable;
        }

        /// HP_SYS_CLKRST TIMERGRPn_CTRL0 is shared with the sibling timer, the
        /// watchdog and the group gate: read-modify-write under the mask.
        /// Source 0 = XTAL (timer_ll.h:92-124); gate per timer (timer_ll.h:132-152).
        fn set_clock(timer: Timer, source_sel: u2, enabled: u1) void {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            var word = clock_register.read();
            switch (timer) {
                inline else => |t| {
                    @field(word, group_prefix ++ prefix(t) ++ "_SRC_SEL") = source_sel;
                    @field(word, group_prefix ++ prefix(t) ++ "_CLK_EN") = enabled;
                },
            }
            clock_register.write(word);
        }

        fn read_clock(timer: Timer) struct { source: u2, enabled: u1 } {
            const word = clock_register.read();
            return switch (timer) {
                inline else => |t| .{
                    .source = @field(word, group_prefix ++ prefix(t) ++ "_SRC_SEL"),
                    .enabled = @field(word, group_prefix ++ prefix(t) ++ "_CLK_EN"),
                },
            };
        }

        /// Stop the counter and its alarm, mask and acknowledge its event.
        /// Caller holds the critical section. TRM §7.7.2.
        fn quiesce(timer: Timer) void {
            switch (timer) {
                inline else => |t| shared.modify(register(t, "CONFIG"), .{ .T_EN = 0, .T_ALARM_EN = 0 }),
            }
            shared.update(shared.VolatileWord{ .ptr = &regs.INT_ENA_TIMERS.raw }, int_bit(timer), 0);
            regs.INT_CLR_TIMERS.write_raw(int_bit(timer));
        }

        /// Divider, direction, reload and initial count for a stopped timer.
        /// The divider changes only with T_EN = 0, then T_DIVCNT_RST restarts the
        /// prescaler (TRM §7.4.1; timer_ll.h:166-174). TxLOAD copies the load
        /// registers into the counter (TRM §7.4.4; timer_ll.h:232-236).
        fn program(timer: Timer, field: u16, initial: Count) void {
            switch (timer) {
                inline else => |t| {
                    shared.modify(register(t, "CONFIG"), .{ .T_EN = 0, .T_ALARM_EN = 0, .T_INCREASE = 1, .T_AUTORELOAD = 0, .T_DIVIDER = field });
                    shared.modify(register(t, "CONFIG"), .{ .T_DIVCNT_RST = 1 });
                    register(t, "LOADLO").write_raw(@truncate(initial));
                    register(t, "LOADHI").write_raw(@truncate(initial >> 32));
                    register(t, "LOAD").write_raw(1);
                },
            }
        }

        fn program_alarm(timer: Timer, alarm: Alarm) void {
            switch (timer) {
                inline else => |t| {
                    // TRM §7.4.3: write the target before enabling the alarm.
                    register(t, "ALARMLO").write_raw(@truncate(alarm.target));
                    register(t, "ALARMHI").write_raw(@truncate(alarm.target >> 32));
                    register(t, "LOADLO").write_raw(@truncate(alarm.reload));
                    register(t, "LOADHI").write_raw(@truncate(alarm.reload >> 32));
                    shared.modify(register(t, "CONFIG"), .{ .T_AUTORELOAD = @intFromBool(alarm.mode == .periodic) });
                },
            }
        }

        fn counter_enabled(timer: Timer) bool {
            return switch (timer) {
                inline else => |t| register(t, "CONFIG").read().T_EN != 0,
            };
        }

        const LatchPort = struct {
            timer: Timer,
            /// Caller deadline; null for a frozen counter bounded by polls only.
            budget: ?*Budget,
            polls: u32,

            pub fn trigger(port: *LatchPort) void {
                switch (port.timer) {
                    inline else => |t| register(t, "UPDATE").write_raw(@as(u32, 1) << 31),
                }
            }

            pub fn pending(port: *LatchPort) bool {
                return switch (port.timer) {
                    inline else => |t| register(t, "UPDATE").read().T_UPDATE != 0,
                };
            }

            pub fn expired(port: *LatchPort) error{SystimerUnavailable}!bool {
                if (port.polls == 0) return true;
                port.polls -= 1;
                const budget = port.budget orelse return false;
                const now = try tick();
                return budget.expired(now);
            }

            pub fn low(port: *LatchPort) u32 {
                return switch (port.timer) {
                    inline else => |t| register(t, "LO").raw,
                };
            }

            pub fn high(port: *LatchPort) u32 {
                return switch (port.timer) {
                    inline else => |t| register(t, "HI").raw,
                };
            }
        };

        /// Bounded count snapshot; no machine state is read or written.
        fn latch(timer: Timer, budget: ?*Budget, polls: u32) Error!Count {
            var port: LatchPort = .{ .timer = timer, .budget = budget, .polls = polls };
            return logic.latch(&port);
        }

        /// Claim one timer: gate the group bus clock (no reset; a live sibling
        /// or watchdog is preserved), select XTAL for this timer and stop it.
        pub fn claim(self: *Self, timer: Timer, interrupt: ?microzig.cpu.Interrupt) Error!void {
            guard.require_primary();
            if (irq.current_level() != 0) return error.Busy;
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            const index = @backingInt(timer);
            if (owners[index] != null) return error.Busy;
            if (self.machines[index].phase != .off) return error.Busy;
            if (interrupt) |line| try route.check_available(source(timer), line);
            try self.machines[index].claim();
            errdefer self.machines[index] = .{};
            try self.leases[index].claim(peripheral, .xtal);
            self.interrupts[index] = interrupt;
            const previous = read_clock(timer);
            self.previous_clock[index] = .{ .source = previous.source, .enabled = previous.enabled };
            set_clock(timer, 0, 1);
            quiesce(timer);
            program(timer, default_field, 0);
            owners[index] = self;
            if (interrupt) |line| {
                self.previous_priority[index] = irq.get_priority(line);
                irq.disable(line);
                irq.clear_pending(line);
                irq.set_type(line, .level);
                irq.set_priority(line, .lowest);
                irq.map(source(timer), line);
                irq.enable(line);
            }
        }

        /// Counter rate in Hz rounded down. Use `ticks_from_us` for durations.
        pub fn rate_hz(self: *Self, timer: Timer) Error!u32 {
            guard.require_primary();
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            try self.owned(timer);
            return tick_hz(self.leases[@backingInt(timer)].rate_hz, self.config[@backingInt(timer)].divider);
        }

        /// Convert using the claimed timer's source frequency and divider.
        pub fn ticks_from_us(self: *Self, timer: Timer, us: u64) Error!Count {
            guard.require_primary();
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            try self.owned(timer);
            const index = @backingInt(timer);
            return logic.ticks_from_us(self.leases[index].rate_hz, self.config[index].divider, us);
        }

        pub fn configure(self: *Self, timer: Timer, config: Config) Error!void {
            guard.require_primary();
            if (irq.current_level() != 0) return error.Busy;
            const field = try divider_field(config.divider);
            _ = try tick_hz(clocks.xtal_hz, config.divider);
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            try self.owned(timer);
            self.record_locked(timer);
            const index = @backingInt(timer);
            try self.machines[index].configure();
            self.config[index] = config;
            self.alarm[index] = null;
            program(timer, field, config.initial);
        }

        /// Alarm target and reload; null runs the counter free with no alarm.
        /// Changes only while stopped (design binding table, TIMG row).
        /// With an interrupt line, choose a periodic interval well above the
        /// handler's run time so foreground code can run between interrupts.
        pub fn set_alarm(self: *Self, timer: Timer, alarm: ?Alarm) Error!void {
            guard.require_primary();
            if (irq.current_level() != 0) return error.Busy;
            if (alarm) |value| try logic.validate_alarm(value);
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            try self.owned(timer);
            self.record_locked(timer);
            const index = @backingInt(timer);
            try self.machines[index].configure();
            self.alarm[index] = alarm;
            if (alarm) |value| program_alarm(timer, value) else switch (timer) {
                inline else => |t| shared.modify(register(t, "CONFIG"), .{ .T_AUTORELOAD = 0, .T_ALARM_EN = 0 }),
            }
        }

        /// Start counting from the current count. A one-shot alarm whose target
        /// has already passed fires at once (TRM Table 7.4-1).
        pub fn start(self: *Self, timer: Timer) Error!u64 {
            guard.require_primary();
            if (irq.current_level() != 0) return error.Busy;
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            try self.owned(timer);
            self.record_locked(timer);
            const index = @backingInt(timer);
            const alarm = self.alarm[index];
            const generation = try self.machines[index].start(if (alarm) |value| value.mode else null);
            self.final_polls[index] = final_latch_attempts;
            regs.INT_CLR_TIMERS.write_raw(int_bit(timer));
            if (self.interrupts[index]) |line| {
                irq.clear_pending(line);
                if (alarm != null) shared.update(shared.VolatileWord{ .ptr = &regs.INT_ENA_TIMERS.raw }, 0, int_bit(timer));
            }
            switch (timer) {
                inline else => |t| shared.modify(register(t, "CONFIG"), .{ .T_EN = 1, .T_ALARM_EN = @intFromBool(alarm != null) }),
            }
            return generation;
        }

        /// Record this timer's raw alarm bit. Caller holds the critical section.
        fn record_locked(self: *Self, timer: Timer) void {
            const index = @backingInt(timer);
            const machine = &self.machines[index];
            const alarm = regs.INT_RAW_TIMERS.raw & int_bit(timer) != 0;
            if (!alarm) return;
            regs.INT_CLR_TIMERS.write_raw(int_bit(timer));
            const was_active = machine.phase == .active;
            machine.reconcile(.{ .alarm = true });
            if (!was_active) return;
            if (machine.phase == .draining) {
                // One-shot: the alarm ended the generation (TRM §7.7.2).
                quiesce(timer);
            } else if (machine.mode == .periodic and !self.inhibit_rearm) {
                // Periodic: hardware cleared T_ALARM_EN at the alarm (TRM §7.4.3).
                switch (timer) {
                    inline else => |t| shared.modify(register(t, "CONFIG"), .{ .T_ALARM_EN = 1 }),
                }
            }
        }

        fn handle(timer: Timer) void {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            const self = owners[@backingInt(timer)] orelse {
                irq.map(source(timer), null);
                return;
            };
            self.isr_count[@backingInt(timer)] +|= 1;
            self.record_locked(timer);
        }

        /// ISR for timer 0's alarm; records bounded register events only.
        pub fn timer0_interrupt_handler(_: *microzig.cpu.TrapFrame) callconv(.c) void {
            guard.require_primary();
            handle(.t0);
        }

        /// ISR for timer 1's alarm; records bounded register events only.
        pub fn timer1_interrupt_handler(_: *microzig.cpu.TrapFrame) callconv(.c) void {
            guard.require_primary();
            handle(.t1);
        }

        pub fn interrupts_seen(self: *Self, timer: Timer) Error!u32 {
            guard.require_primary();
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            try self.owned(timer);
            return self.isr_count[@backingInt(timer)];
        }

        /// Drain: once the counter is frozen, latch its final count and publish.
        fn service(self: *Self, timer: Timer) Error!void {
            const index = @backingInt(timer);
            {
                const cs = microzig.interrupt.enter_critical_section();
                defer cs.leave();
                try self.owned(timer);
                self.record_locked(timer);
                const phase = self.machines[index].phase;
                if (phase != .draining and phase != .stopping) return;
                if (counter_enabled(timer)) quiesce(timer);
            }
            // The counter no longer moves, so the latch result is final.
            const final = latch(timer, null, final_latch_polls) catch null;
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            const machine = &self.machines[index];
            if (machine.phase != .draining and machine.phase != .stopping) return;
            self.record_locked(timer);
            if (final) |count| {
                machine.reconcile(.{ .final = count });
            } else if (self.final_polls[index] == 0) {
                machine.failed_stop();
            } else {
                self.final_polls[index] -= 1;
            }
        }

        /// Non-destructive bounded count read; legal while running.
        pub fn read(self: *Self, timer: Timer, timeout_us: u32, poll_limit: u32) Error!Count {
            guard.require_primary();
            if (irq.current_level() != 0) return error.Busy;
            // Admission precedes deadline creation: an unclaimed or stopping
            // timer is refused without reading SYSTIMER.
            {
                const cs = microzig.interrupt.enter_critical_section();
                defer cs.leave();
                try self.owned(timer);
                self.record_locked(timer);
                try self.machines[@backingInt(timer)].read();
            }
            var budget = Budget.init(try tick(), timeout_us, poll_limit, microzig.hal.systimer.ticks_per_us()) catch return error.InvalidDeadline;
            return latch(timer, &budget, std.math.maxInt(u32));
        }

        pub fn status(self: *Self, timer: Timer) Error!Phase {
            guard.require_primary();
            if (irq.current_level() != 0) return error.Busy;
            try self.service(timer);
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            return self.machines[@backingInt(timer)].phase;
        }

        pub fn poll(self: *Self, timer: Timer) Error!?Completion {
            guard.require_primary();
            if (irq.current_level() != 0) return error.Busy;
            try self.service(timer);
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            const machine = &self.machines[@backingInt(timer)];
            if (machine.phase == .fault) return null;
            return machine.poll();
        }

        pub fn cancel(self: *Self, timer: Timer) Error!void {
            guard.require_primary();
            if (irq.current_level() != 0) return error.Busy;
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            try self.owned(timer);
            self.inhibit_rearm = true;
            defer self.inhibit_rearm = false;
            // An alarm may have latched since the last service. Capture it
            // before cancellation assigns an outcome, under this same mask.
            self.record_locked(timer);
            const machine = &self.machines[@backingInt(timer)];
            const was_active = machine.phase == .active or machine.phase == .draining;
            try machine.cancel();
            if (!was_active) return;
            switch (timer) {
                inline else => |t| shared.modify(register(t, "CONFIG"), .{ .T_EN = 0 }),
            }
            // An alarm that latched before T_EN fell still counts.
            self.record_locked(timer);
            quiesce(timer);
        }

        /// Cancel and drain within the given budget. If SYSTIMER fails after
        /// cancellation, status or poll can still finish draining.
        pub fn stop(self: *Self, timer: Timer, timeout_us: u32, poll_limit: u32) Error!void {
            guard.require_primary();
            if (irq.current_level() != 0) return error.Busy;
            {
                const cs = microzig.interrupt.enter_critical_section();
                defer cs.leave();
                try self.owned(timer);
            }
            var budget = Budget.init(try tick(), timeout_us, poll_limit, microzig.hal.systimer.ticks_per_us()) catch return error.InvalidDeadline;
            try self.cancel(timer);
            while (true) {
                const phase = try self.status(timer);
                if (phase == .fault) return error.Failed;
                const stop_now = try tick();
                if (phase == .ready) {
                    if (budget.expired(stop_now)) return error.Failed;
                    return;
                }
                if (budget.expired(stop_now)) {
                    const cs = microzig.interrupt.enter_critical_section();
                    defer cs.leave();
                    self.machines[@backingInt(timer)].failed_stop();
                    return error.Failed;
                }
            }
        }

        /// Group reset, admitted only while the sibling timer is unclaimed.
        /// The lease reset disables the restored flash-boot watchdog before
        /// returning (timg_ll.h:35-75); this timer's configuration is reapplied.
        pub fn recover(self: *Self, timer: Timer) Error!void {
            guard.require_primary();
            if (irq.current_level() != 0) return error.Busy;
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            try self.owned(timer);
            const index = @backingInt(timer);
            const machine = &self.machines[index];
            switch (machine.phase) {
                .active, .draining, .stopping => return error.Busy,
                .ready => if (machine.terminal != null) return error.Busy,
                .off, .fault => {},
            }
            if (owners[1 - index] != null) return error.Failed;
            try self.leases[index].check_reset();
            machine.phase = .fault;
            try self.leases[index].reset();
            // The stored divider was validated when this configuration was accepted.
            const field = divider_field(self.config[index].divider) catch unreachable;
            quiesce(timer);
            program(timer, field, self.config[index].initial);
            if (self.alarm[index]) |value| program_alarm(timer, value);
            if (self.interrupts[index]) |line| irq.clear_pending(line);
            try machine.recover(true);
        }

        pub fn deinit(self: *Self, timer: Timer) Error!void {
            guard.require_primary();
            if (irq.current_level() != 0) return error.Busy;
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            const index = @backingInt(timer);
            if (owners[index] != self) return;
            self.record_locked(timer);
            try self.machines[index].deinit();
            quiesce(timer);
            if (self.interrupts[index]) |line| {
                irq.disable(line);
                irq.map(source(timer), null);
                irq.clear_pending(line);
                irq.set_priority(line, self.previous_priority[index]);
            }
            owners[index] = null;
            set_clock(timer, self.previous_clock[index].source, self.previous_clock[index].enabled);
            try self.leases[index].deinit();
            self.interrupts[index] = null;
            self.previous_priority[index] = undefined;
            self.previous_clock[index] = undefined;
            self.config[index] = .{};
            self.alarm[index] = null;
            self.final_polls[index] = 0;
            self.isr_count[index] = 0;
        }
    };
}
