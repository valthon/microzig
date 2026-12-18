//! RP2350 switched-core power-down, abort and boot evidence.

const std = @import("std");
const microzig = @import("microzig");
const root = @import("root");
const aon = @import("always_on_timer.zig");
const gpio = @import("gpio.zig");
const hw = @import("hw.zig");
const irq = @import("low_power_irq.zig");
const wake_plan = @import("low_power_plan.zig");
const plan = @import("low_power_powman_plan.zig");

const POWMAN = microzig.chip.peripherals.POWMAN;
const PSM = microzig.chip.peripherals.PSM;
const SYSINFO = microzig.chip.peripherals.SYSINFO;

pub const Domains = plan.Domains;
pub const WakePin = struct { pin: gpio.Pin, high: bool };

// RP2350 datasheet §6.4. SCRATCH, BOOT and the interrupt registers are unprotected.
const password: u32 = 0x5afe_0000;
const state_latches: u32 = 0b11 << 8;
const state_irqs: u32 = 0b11 << 2;
const pwrup_enable: u32 = 1 << 6;
const pwrup_direction: u32 = 1 << 7;
const pwrup_status: u32 = 1 << 9;
pub const state_read_limit = 500; // Pico SDK 2.3.1 hardware_powman/powman.c
pub const spurious_wfi_limit = 16;

const pwrup = @as(*volatile [4]@TypeOf(POWMAN.PWRUP0), @ptrCast(&POWMAN.PWRUP0));

pub fn check(domains: Domains, pins: []const WakePin) error{ Busy, InvalidPin, Rejected }!u4 {
    // RP2350-E19: setting any FRCE_OFF bit other than PROC1 may hang the bootrom.
    var force_off = PSM.FRCE_OFF.read();
    force_off.PROC1 = 0;
    if (@as(u32, @bitCast(force_off)) != 0) return error.Busy;

    if (pins.len > pwrup.len) return error.InvalidPin;
    // RP2350 datasheet Table 545: PWRUP source selection is package-dependent.
    const gpio_count: u6 = if (SYSINFO.PACKAGE_SEL.read().PACKAGE_SEL == 1) 30 else 48;
    for (pins) |pin| {
        if (@backingInt(pin.pin) >= gpio_count) return error.InvalidPin;
    }

    const state = POWMAN.STATE.read();
    if (state.WAITING != 0 or state.CHANGING != 0) return error.Busy;
    return plan.encode_state(domains, state.CURRENT);
}

pub fn slots_enabled() bool {
    for (pwrup) |*reg| {
        if (reg.raw & pwrup_enable != 0) return true;
    }
    return false;
}

/// Switch the live AON tick without stopping or reloading its count. The
/// bound counts cycles at the 150 MHz rated system clock (RP2350 Table 573).
pub fn switch_aon_tick(source: aon.ClockSource) error{Timeout}!void {
    if (source == .none or !aon.is_enabled() or
        (aon.get_clock_source() == source and !aon.clock_switch_pending())) return;
    aon.request_clock_source(source);
    // RP2350 §12.10.5: wait for the active source and for the request
    // bits to clear, in the same snapshot.
    const selected: u32 = switch (source) {
        .xosc => 1 << 16,
        .lposc => 1 << 17,
        .gpio_1khz, .none => unreachable,
    };
    _ = try @import("clocks/common.zig").poll_register(&POWMAN.TIMER.raw, 0x7_0700, selected, 300_000, 2000);
}

pub const Transaction = struct {
    requested: bool = false,
    original_request: u4 = 0,
    cancel_target: ?u4 = null,
    record: ?plan.Record = null,

    fn save(self: *Transaction, entry: plan.Record) void {
        (WakeHardware{}).write_record(entry);
        self.record = entry;
    }

    /// Assumes wake ownership checks passed and the core-local interrupt mask
    /// and enables have been saved, with interrupts masked and lines disabled.
    pub fn prepare(
        self: *Transaction,
        state: u4,
        pins: []const WakePin,
        alarm_ms: ?u64,
        ignore_debugger: bool,
        vreg_unlock: bool,
    ) error{Timeout}!void {
        var preparation: plan.Preparation = .{ .record = .{
            .requested_state = state,
            .alarm = false,
            .pins = 0,
            .ignore_debugger = false,
            .aon_dividers_saved = true,
        } };

        const boot = plan.boot_words(aon.p1_divider_record());
        POWMAN.BOOT0.write_raw(boot[0]);
        POWMAN.BOOT1.write_raw(boot[1]);
        POWMAN.BOOT2.write_raw(boot[2]);
        POWMAN.BOOT3.write_raw(boot[3]);
        self.save(preparation.record);
        hw.clear_alias(&POWMAN.SEQ_CFG).write_raw(password | preparation.seq_cfg_clear);

        for (pins, 0..) |pin, i| {
            preparation.record.pins |= @as(u4, 1) << @as(u2, @intCast(i));
            self.save(preparation.record);
            // O4: the caller configured the pad before entry.
            const direction: u32 = if (pin.high) pwrup_direction else 0;
            pwrup[i].write_raw(password | @backingInt(pin.pin) | direction);
            hw.clear_alias(&pwrup[i]).write_raw(password | pwrup_status);
            hw.set_alias(&pwrup[i]).write_raw(password | pwrup_enable);
        }

        if (alarm_ms) |ms| {
            preparation.record.alarm = true;
            self.save(preparation.record);
            aon.alarm.clear_expired();
            aon.alarm.set_time(ms, false);
            aon.alarm.set_power_up();
            aon.alarm.enable();
        }
        if (ignore_debugger and POWMAN.DBG_PWRCFG.read().IGNORE == 0) {
            preparation.record.ignore_debugger = true;
            self.save(preparation.record);
            hw.set_alias(&POWMAN.DBG_PWRCFG).write_raw(password | 1);
        }
        try switch_aon_tick(.lposc);
        if (vreg_unlock) hw.set_alias(&POWMAN.VREG_CTRL).write_raw(password | (1 << 13));

        clear_state_latches();
        irq.clear_pending(.POWMAN_IRQ_POW);
        irq.clear_pending(.POWMAN_IRQ_TIMER);
        preparation.record.state_irqs = true;
        self.save(preparation.record);
        hw.set_alias(&POWMAN.INTE).write_raw(state_irqs);
        irq.enable(.POWMAN_IRQ_POW);
        irq.enable(.POWMAN_IRQ_TIMER);
    }

    /// §6.2.3.1: the successful path powers off the processors in WFI.
    /// Any error requires `restore`, including an immediate rejection.
    pub fn request(self: *Transaction, state: u4, poll_only: bool) plan.Abort {
        self.requested = true;
        self.original_request = state;
        clear_state_latches();
        const Request = struct {
            pub fn read_time(_: @This()) u64 {
                return aon.get_time();
            }

            pub fn save_time(_: @This(), stamp: u32) void {
                POWMAN.SCRATCH6.write_raw(stamp);
            }

            pub fn write_request(_: @This(), requested: u4) void {
                write_state_request(requested);
            }
        };
        const request_ms = plan.issue_request(Request{}, state);
        var status = POWMAN.STATE.read();
        if (@hasDecl(root, "low_power_test") and @hasDecl(root.low_power_test, "powman_request_sample"))
            root.low_power_test.powman_request_sample(request_ms, poll_only, @bitCast(status));
        var reads: u16 = 1;
        var wfi_returns: u8 = 0;
        defer if (@hasDecl(root, "low_power_test") and @hasDecl(root.low_power_test, "powman_waiting")) {
            const pending: u2 = @as(u2, @intFromBool(irq.pending(.POWMAN_IRQ_POW))) |
                @as(u2, @intFromBool(irq.pending(.POWMAN_IRQ_TIMER))) << 1;
            root.low_power_test.powman_waiting(reads, pending);
            if (@hasDecl(root.low_power_test, "powman_wfi_returns")) root.low_power_test.powman_wfi_returns(wfi_returns);
        };

        // The request can take several clk_pow cycles to become visible.
        while (self.observe(status, poll_only) == .pending and reads < state_read_limit) {
            status = POWMAN.STATE.read();
            reads += 1;
        }

        if (poll_only) {
            const timer = @import("system_timer.zig").num(0);
            const common = @import("clocks/common.zig");
            const sys_limit = comptime @max(common.max_sys_hz, microzig.hal.clock_config.get_frequency(.clk_sys) orelse 0);
            var wait: wake_plan.TimerWait = .{
                .start = timer.read_low(),
                .duration_us = 500_000,
                .reads_left = sys_limit / 2,
            };
            while (self.observe(status, true) == .waiting and wait.poll(timer) == .waiting)
                status = POWMAN.STATE.read();
        } else {
            while (self.observe(status, false) == .waiting and wfi_returns < spurious_wfi_limit) {
                irq.wait();
                wfi_returns += 1;
                status = POWMAN.STATE.read();
                if (self.observe(status, false) == .waiting) {
                    irq.clear_pending(.POWMAN_IRQ_POW);
                    irq.clear_pending(.POWMAN_IRQ_TIMER);
                    status = POWMAN.STATE.read();
                }
            }
        }

        // Recheck before issuing a cancel. Wake sources stay armed until
        // there is proof the original request aborted or was cancelled.
        status = POWMAN.STATE.read();
        switch (self.observe(status, poll_only)) {
            .woken => return error.Woken,
            .rejected => return error.Rejected,
            else => {},
        }
        self.cancel_target = status.CURRENT;
        write_state_request(status.CURRENT);
        // D1 disables the watchdog. An unresolved cancel cannot safely
        // return to its caller, even after the normal read bound expires.
        var cancel_reads: u16 = 0;
        while (true) {
            cancel_reads +|= 1;
            switch (self.observe(POWMAN.STATE.read(), poll_only)) {
                .woken => {
                    // The alarm can make the first cancel write be ignored.
                    // Retry only after Restore releases the aborting alarm.
                    self.cancel_target = null;
                    return error.Woken;
                },
                .cancelled => {
                    self.requested = false;
                    if (@hasDecl(root, "low_power_test") and @hasDecl(root.low_power_test, "powman_cancel")) root.low_power_test.powman_cancel(cancel_reads);
                    return error.Timeout;
                },
                else => {},
            }
        }
    }

    fn observe(self: *const Transaction, status: State, poll_only: bool) plan.RequestStatus {
        const result = plan.request_status(@bitCast(status), self.original_request, self.cancel_target);
        if (@hasDecl(root, "low_power_test") and @hasDecl(root.low_power_test, "powman_observe") and poll_only)
            root.low_power_test.powman_observe(result == .waiting);
        if (result == .committed) {
            microzig.hal.low_power.mark_power_down_committed();
            if (@hasDecl(root, "low_power_test") and @hasDecl(root.low_power_test, "powman_committed") and poll_only)
                root.low_power_test.powman_committed();
            while (true) irq.wait();
        }
        return result;
    }

    pub fn release(self: *Transaction) void {
        var entry = self.record orelse return;
        plan.release_wakes(WakeHardware{}, entry);
        if (entry.state_irqs) {
            if (!self.requested) clear_state_latches();
            irq.clear_pending(.POWMAN_IRQ_POW);
            irq.clear_pending(.POWMAN_IRQ_TIMER);
            microzig.cpu.interrupt.disable(.POWMAN_IRQ_POW);
            microzig.cpu.interrupt.disable(.POWMAN_IRQ_TIMER);
        }
        entry.pins = 0;
        entry.alarm = false;
        entry.state_irqs = false;
        self.save(entry);
    }

    pub fn confirm_cancel(self: *Transaction) error{Timeout}!void {
        if (self.requested and self.cancel_target == null) {
            const current = POWMAN.STATE.read().CURRENT;
            self.cancel_target = current;
            write_state_request(current);
        }
        try wake_plan.finish_powman_cancel(self, self.requested);
    }

    pub fn wait_cancel(self: *Transaction) error{Timeout}!void {
        var reads: u16 = 0;
        defer if (@hasDecl(root, "low_power_test") and @hasDecl(root.low_power_test, "powman_cancel")) root.low_power_test.powman_cancel(reads);
        while (true) {
            reads += 1;
            const status = POWMAN.STATE.read();
            const result = self.observe(status, false);
            if (result == .cancelled or (result == .woken and status.WAITING == 0 and status.CHANGING == 0 and
                status.REQ == self.cancel_target.? and status.CURRENT == self.cancel_target.?)) break;
            if (reads == state_read_limit) return error.Timeout;
        }
        clear_state_latches();
        self.requested = false;
    }

    pub fn clear_evidence(self: *Transaction) void {
        const entry = self.record orelse return;
        if (entry.ignore_debugger) (WakeHardware{}).clear_ignore();
        clear_retained_record(entry);
        self.record = null;
    }
};

const WakeHardware = struct {
    pub fn write_record(_: @This(), entry: plan.Record) void {
        POWMAN.SCRATCH7.write_raw(@bitCast(entry));
    }

    pub fn arm_alarm(_: @This(), time: u64) void {
        aon.alarm.clear_expired();
        aon.alarm.set_time(time, true);
    }

    pub fn enable_timer_irq(_: @This()) void {
        aon.irq.enable();
    }

    pub fn disarm_slot(_: @This(), slot: usize) void {
        const reg = &pwrup[slot];
        hw.clear_alias(reg).write_raw(password | pwrup_enable);
        hw.clear_alias(reg).write_raw(password | pwrup_status);
    }

    pub fn disarm_alarm(_: @This(), power_up: bool) void {
        if (power_up) aon.alarm.clear_power_up();
        aon.alarm.disable();
        aon.alarm.clear_expired();
    }

    pub fn disable_timer_irq(_: @This()) void {
        aon.irq.disable();
    }

    pub fn disable_state_irqs(_: @This()) void {
        hw.clear_alias(&POWMAN.INTE).write_raw(state_irqs);
    }

    pub fn clear_ignore(_: @This()) void {
        hw.clear_alias(&POWMAN.DBG_PWRCFG).write_raw(password | 1);
    }

    pub fn discard_record(_: @This()) void {
        POWMAN.SCRATCH6.write_raw(0);
        POWMAN.SCRATCH7.write_raw(0);
        clear_divider_payload();
    }
};

pub fn arm_immediate_alarm(time: u64, timer_irq: bool) void {
    plan.arm_immediate_alarm(WakeHardware{}, time, timer_irq);
}

pub fn release_immediate_alarm() void {
    const entry = plan.Record.decode(POWMAN.SCRATCH7.raw).?;
    plan.release_wakes(WakeHardware{}, entry);
    clear_retained_record(entry);
}

fn clear_retained_record(entry: plan.Record) void {
    if (entry.requested_state & 8 != 0) POWMAN.SCRATCH6.write_raw(0);
    POWMAN.SCRATCH7.write_raw(0);
    // Consume the marker before erasing the payload. A reset after the marker
    // write will ignore the leftover words, which have no boot-vector magic.
    if (entry.aon_dividers_saved) clear_divider_payload();
}

fn write_state_request(state: u4) void {
    POWMAN.STATE.write_raw(password | (@as(u32, state) << 4));
}

fn clear_state_latches() void {
    hw.clear_alias(&POWMAN.STATE).write_raw(password | state_latches);
}

const State = @TypeOf(POWMAN.STATE.read());

fn clear_divider_payload() void {
    POWMAN.BOOT1.write_raw(0);
    POWMAN.BOOT2.write_raw(0);
}

pub const RawEvidence = plan.RawEvidence;

pub const WakeReason = struct {
    cause: plan.Cause,
    gpio_mask: u64 = 0,
    off_ms: ?u32 = null,
    requested_state: ?u4 = null,
    raw: RawEvidence,
};

var evidence: ?WakeReason = null;

pub fn wake_reason() WakeReason {
    return evidence orelse @panic("capture POWMAN boot evidence before reading the wake reason");
}

const Persistent = blk: {
    if (microzig.config.ram_image) @compileError("POWMAN persistent storage requires an RP2350 flash image");
    const stack_in_ram1 = switch (microzig.config.stack) {
        .ram_region_index => |index| index == 1,
        .ram_region_name => |name| std.mem.eql(u8, name, "ram1"),
        .address => |address| address > 0x20080000 and address <= 0x20081000,
        .symbol_name => false,
    };
    if (stack_in_ram1) @compileError("POWMAN persistent storage conflicts with a stack in ram1");
    break :blk [4096]u8;
};

pub var persistent: Persistent linksection(".powman_persistent") = undefined;

/// Runs once, before the HAL changes clocks or reset state. Boot owns the
/// software evidence and consumes the hardware latches only after reading it.
pub fn capture_boot_evidence() void {
    if (evidence != null) return;
    const reset = POWMAN.CHIP_RESET.read();
    const raw: RawEvidence = .{
        .chip_reset = @bitCast(reset),
        .last_swcore_pwrup = POWMAN.LAST_SWCORE_PWRUP.raw,
        .current_pwrup_req = POWMAN.CURRENT_PWRUP_REQ.raw,
        .pwrup = .{ POWMAN.PWRUP0.raw, POWMAN.PWRUP1.raw, POWMAN.PWRUP2.raw, POWMAN.PWRUP3.raw },
        .timer = POWMAN.TIMER.raw,
        .time_ms = aon.get_time(),
        .scratch6 = POWMAN.SCRATCH6.raw,
        .scratch7 = POWMAN.SCRATCH7.raw,
    };
    // RP2350 Table 521: watchdog and debugger resets can retain POWMAN
    // without HAD_SWCORE_PD. That bit qualifies the wake reason only.
    const records = plan.release_boot_wakes(WakeHardware{}, raw.chip_reset, raw.scratch7);
    switch (plan.boot_dividers(raw.chip_reset, records.retained)) {
        .reset => aon.clear_boot_admission(),
        .restore => aon.restore_p1_dividers(.{ POWMAN.BOOT1.raw, POWMAN.BOOT2.raw }),
        .keep_initial => {},
    }
    if (records.retained) |entry| clear_retained_record(entry);
    const record = records.power_down;
    var result: WakeReason = .{ .cause = if (records.invalid or reset.HAD_SWCORE_PD != 0) .foreign else .cold, .raw = raw };
    if (record) |entry| {
        if (raw.timer & (1 << 1) != 0)
            result.off_ms = @as(u32, @truncate(raw.time_ms)) -% raw.scratch6;
        result.requested_state = entry.requested_state;
        const source = plan.decode_wake_source(entry, raw);
        result.gpio_mask = source.gpio_mask;
        result.cause = source.cause;
    }

    if (!microzig.config.ram_image and (record == null or (record.?.requested_state & 1) != 0)) {
        @import("powman_persistent.zig").clear();
    }
    evidence = result;
}
