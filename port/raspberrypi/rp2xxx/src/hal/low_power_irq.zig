//! Core-local state used by masked WFI transactions. The caller keeps interrupts
//! globally masked through capture, wake-line setup, and restore.
const microzig = @import("microzig");
const plan = @import("low_power_plan.zig");
const compatibility = @import("compatibility.zig");
const cpu = microzig.cpu;
const Interrupt = cpu.Interrupt;

const arm = compatibility.arch != .riscv;
const rp2040 = compatibility.chip == .RP2040;
const nvic = cpu.peripherals.nvic;
const scb = cpu.peripherals.scb;
const systick = cpu.peripherals.systick;
const csr = cpu.csr;

// RP2350 §3.8.9 (MIE/MIP, MSLEEP).
const mie_software: u32 = 1 << 3;
const mie_timer: u32 = 1 << 7;
const mie_external: u32 = 1 << 11;
const deep_sleep: u32 = 1 << 0;
const powerdown: u32 = 1 << 1;

pub const in_isr = cpu.executing_isr;

// RP2350 §3.7.5.1, Table 371. Request NVIC wake for masked WFI.
const use_eppb = arm and !rp2040 and microzig.options.hal.bootmeta.image_def_exe_security != .non_secure;
const sleepctrl = if (use_eppb) &microzig.chip.peripherals.EPPB.SLEEPCTRL else {};
const SleepControl = if (use_eppb) @TypeOf(sleepctrl.read()) else void;

pub const wic_wait_us = 1000;

pub const Snapshot = if (arm) ArmSnapshot else Hazard3Snapshot;

/// Synchronize the Cortex-M33 sleep handshake left by the ROM flash-update
/// reboot. See Pico SDK 2.3.1 runtime_init_rp2350_sleep_fix and RP2350
/// §5.2.4.1 (FLASH_UPDATE) and §6.5.2 (system clock request handshake).
pub fn sync_arm_sleep_after_flash_update() void {
    if (!use_eppb) return;
    const rom = microzig.hal.rom;
    const lookup = rom.lookup_function(.get_sys_info) orelse return;
    const get_sys_info: *const rom.signatures.get_sys_info = @ptrCast(@alignCast(lookup));
    var info: [5]u32 = undefined;
    if (get_sys_info(&info, info.len, 0x40) != info.len or info[0] != 0x40) return;
    if (!plan.arm_boot_needs_sleep_sync(@truncate(info[1] >> 8))) return;

    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    // RP2350 Table 95, software-only IRQs 46–51. Borrow a clean slot and
    // preserve the pending state of every other interrupt.
    const available = (@as(u32, 0x3f) << (46 - 32)) & ~nvic.ISPR[1];
    if (available == 0) return;
    const bit = @as(u32, 1) << @as(u5, @intCast(@ctz(available)));
    const enables = [2]u32{ nvic.ISER[0], nvic.ISER[1] };
    nvic.ICER[0] = 0xffff_ffff;
    nvic.ICER[1] = 0xffff_ffff;
    nvic.ISER[1] = bit;
    pend_and_wait(bit, &nvic.ISPR[1]);
    nvic.ICPR[1] = bit;
    nvic.ICER[1] = bit;
    nvic.ISER[0] = enables[0];
    nvic.ISER[1] = enables[1];
}

// The SDK uses one fetch word for these two Thumb instructions. Executing
// from SRAM also avoids depending on XIP while the request is synchronized.
noinline fn pend_and_wait(bit: u32, pending_register: *volatile u32) linksection(".ram_text") void {
    asm volatile (
        \\ .p2align 2
        \\ str.n r0, [r1]
        \\ wfi
        :
        : [bit] "{r0}" (bit),
          [pending] "{r1}" (pending_register),
        : .{ .memory = true });
}

const ArmSnapshot = struct {
    enables: [if (rp2040) 1 else 2]u32,
    sleepdeep: ?u1 = null,
    sleep_control: ?SleepControl = null,
    local: @TypeOf(systick.CTRL.read()),
    disabled: bool = false,

    pub fn capture() ArmSnapshot {
        // The sole read clears COUNTFLAG (2040 Table 89, 2350 Table 195).
        return .{
            .enables = if (rp2040) .{nvic.ISER} else .{ nvic.ISER[0], nvic.ISER[1] },
            .local = plan.capture_systick(&systick.CTRL),
        };
    }

    pub fn disable_non_wake(self: *ArmSnapshot) void {
        self.disabled = true;
        const enables = self.enables;
        if (rp2040) {
            nvic.ICER = enables[0];
        } else {
            nvic.ICER[0] = enables[0];
            nvic.ICER[1] = enables[1];
        }
        systick.CTRL.write(plan.mask_systick(self.local));
    }

    pub fn check_local(self: ArmSnapshot, any_irq: bool, masked_systick: bool) error{WakeIrqPending}!void {
        const status = scb.ICSR.read();
        try plan.check_local_pending(any_irq, !masked_systick and self.local.TICKINT != 0, status.PENDSTSET != 0, status.PENDSVSET != 0);
    }

    pub fn prepare_sleep(self: *ArmSnapshot, _: bool) error{Timeout}!void {
        if (use_eppb) {
            const control = sleepctrl.read();
            self.sleep_control = plan.sleep_control_write(control, control.WICENREQ);
            sleepctrl.write(plan.sleep_control_write(control, 0));
            const ack_mask = 1 << @bitOffsetOf(SleepControl, "WICENACK");
            _ = try @import("clocks/common.zig").poll_register(&sleepctrl.raw, ack_mask, 0, 150_000, wic_wait_us);
        }
        self.sleepdeep = scb.SCR.read().SLEEPDEEP;
        scb.SCR.modify(.{ .SLEEPDEEP = 1 });
        cpu.isb();
    }

    pub fn application_pending(self: ArmSnapshot, exclude: u64) bool {
        const lo = if (rp2040) nvic.ISPR else nvic.ISPR[0];
        const hi = if (rp2040) 0 else nvic.ISPR[1] & self.enables[1];
        const status = scb.ICSR.read();
        return plan.application_pending(@as(u64, hi) << 32 | (lo & self.enables[0]), exclude, true) or
            status.PENDSVSET != 0 or (status.PENDSTSET != 0 and self.local.TICKINT != 0);
    }

    pub fn keep_application_wake(_: *ArmSnapshot) void {}

    pub fn restore(self: ArmSnapshot) void {
        if (self.disabled) {
            const enables = self.enables;
            if (rp2040) {
                nvic.ISER = enables[0];
            } else {
                nvic.ISER[0] = enables[0];
                nvic.ISER[1] = enables[1];
            }
            systick.CTRL.write(self.local);
        }
        if (self.sleepdeep) |value| scb.SCR.modify(.{ .SLEEPDEEP = value });
        if (use_eppb) {
            if (self.sleep_control) |value| sleepctrl.write(value);
        }
    }
};

const Hazard3Snapshot = struct {
    enables: [4]u16,
    mie: u32,
    msleep: ?u32 = null,
    disabled: bool = false,

    pub fn capture() Hazard3Snapshot {
        var saved: [4]u16 = undefined;
        for (&saved, 0..) |*enabled, index| {
            const window: u5 = @intCast(index);
            enabled.* = csr.meiea.read_set(.{ .index = window }).window;
        }
        return .{ .enables = saved, .mie = csr.mie.read_raw() };
    }

    fn disable_external(self: *Hazard3Snapshot) void {
        self.disabled = true;
        for (self.enables, 0..) |enabled, index| {
            csr.meiea.clear(.{ .index = @as(u5, @intCast(index)), .window = enabled });
        }
    }

    pub fn disable_non_wake(self: *Hazard3Snapshot) void {
        self.disable_external();
        csr.mie.clear_raw(mie_software | mie_timer | mie_external);
    }

    pub fn keep_application_wake(self: *Hazard3Snapshot) void {
        // Arming a HAL IRQ can set MEIE. Keep the caller's globally masked
        // external lines masked individually until Restore puts MEIE back.
        if (self.mie & mie_external == 0) self.disable_external();
    }

    pub fn application_pending(self: Hazard3Snapshot, exclude: u64) bool {
        if (csr.mip.read_raw() & self.mie & (mie_software | mie_timer) != 0) return true;
        var external: u64 = 0;
        if (self.mie & mie_external != 0) for (self.enables, 0..) |enabled, index| {
            const window: u5 = @intCast(index);
            const pending_bits = csr.meipa.read_set(.{ .index = window }).window & enabled;
            external |= @as(u64, pending_bits) << @as(u6, @intCast(index * 16));
        };
        return plan.application_pending(external, exclude, self.mie & mie_external != 0);
    }

    pub fn check_local(_: Hazard3Snapshot, _: bool, _: bool) error{WakeIrqPending}!void {}

    pub fn prepare_sleep(self: *Hazard3Snapshot, core1: bool) error{Timeout}!void {
        self.msleep = csr.msleep.read_raw();
        // RP2350-E4: DEEPSLEEP must stay clear on core 1.
        if (core1) csr.msleep.clear_raw(deep_sleep);
        csr.msleep.set_raw(if (core1) powerdown else powerdown | deep_sleep);
    }

    pub fn restore(self: Hazard3Snapshot) void {
        csr.mie.write_raw(self.mie);
        if (self.disabled) for (self.enables, 0..) |enables, index| {
            csr.meiea.set(.{ .index = @as(u5, @intCast(index)), .window = enables });
        };
        if (self.msleep) |value| csr.msleep.write_raw(value);
    }
};

pub fn clear_pending(comptime line: Interrupt) void {
    cpu.interrupt.clear_pending(line);
}

pub fn pending(comptime line: Interrupt) bool {
    return cpu.interrupt.is_pending(line);
}

pub fn forced(comptime line: Interrupt) bool {
    if (arm) return false;
    const index: u6 = @intCast(@backingInt(line));
    return csr.meifa.read_set(.{ .index = @as(u5, @intCast(index / 16)) }).window & (@as(u16, 1) << @as(u4, @truncate(index))) != 0;
}

pub fn check_line(comptime line: Interrupt) plan.OwnershipError!void {
    try plan.check_line(cpu.interrupt.is_enabled(line), forced(line), arm and pending(line));
}

pub fn enable(comptime line: Interrupt) void {
    cpu.interrupt.enable(line);
    enable_external_wake();
}

pub fn enable_external_wake() void {
    if (!arm) csr.mie.set_raw(mie_external);
}

pub fn line_mask(comptime line: Interrupt) u64 {
    return @as(u64, 1) << @as(u6, @intCast(@backingInt(line)));
}

pub inline fn wait() void {
    if (arm) cpu.dsb();
    cpu.wfi();
}
