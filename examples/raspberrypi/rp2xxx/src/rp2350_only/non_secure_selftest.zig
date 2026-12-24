//! Secure core-0 USB judge and core-1 Non-secure RAM-image launcher.
const std = @import("std");
const microzig = @import("microzig");
const cdc_write = @import("cdc_write");
const shared = @import("non_secure_shared.zig");
const hal = microzig.hal;
const chip = microzig.chip.peripherals;
const board = microzig.config.board_name.?;
const timer = hal.system_timer.num(0);
const payload = @embedFile("payload");
const usb = microzig.core.usb;
const Device = hal.usb.Polled(.{});
var device: Device = undefined;
var controller: usb.DeviceController(.{
    .device_triple = .unspecified,
    .bcd_device = .v1_00,
    .serial = "PIOSELFTEST",
    .device_capabilities = Device.device_capabilities,
}, &.{usb.Configuration(
    .{ .attributes = .{ .self_powered = false }, .max_current_ma = 100 },
    .{ .serial = usb.drivers.CDC{ .itf_notifi_str = "Non-secure selftest", .itf_data_str = "Non-secure selftest data" } },
)}) = .init;
var usb_ready = false;

pub const std_options = microzig.std_options(.{});
pub const microzig_options: microzig.Options = .{
    .interrupts = .{ .HardFault = .{ .naked = fault_entry } },
};
pub const panic = std.debug.FullPanic(panic_handler);
comptime {
    _ = microzig.export_startup();
}

fn panic_handler(message: []const u8, _: ?usize) noreturn {
    if (usb_ready and hal.get_cpu_id() == 0) {
        if (cdc_write.identity(&controller)) |owner| _ = emit(owner, "PANIC {s}", .{message});
    }
    boot_select();
}

fn boot_select() noreturn {
    hal.rom.reset_to_usb_boot();
    while (true) {}
}

fn now() u64 {
    return timer.read();
}

/// Send one line to the terminal session that issued the command. Returns false, with the line
/// dropped, once that session has ended.
fn emit(owner: cdc_write.Identity, comptime pattern: []const u8, args: anytype) bool {
    var buffer: [256]u8 = undefined;
    const line = std.mem.print(&buffer, pattern ++ "\r\n", args) catch @panic("Non-secure self-test line too long");
    return cdc_write.write(&device, &controller, owner, line, now, now() + 500_000);
}

// Armv8-M system registers, RP2350 datasheet §3.7 (M33 registers).
const scb = microzig.cpu.peripherals.scb;
// The Non-secure alias of the PPB sits 0x20000 above the Secure one
// (datasheet §2.2.7, table 16: PPB_BASE 0xe0000000, PPB_NONSEC_BASE
// 0xe0020000).
const scb_ns: *volatile microzig.cpu.types.peripherals.SystemControlBlock =
    @ptrFromInt(@intFromPtr(scb) + 0x20000);
// SAU at 0xe000edd0, datasheet §3.7. Same layout as core's m33
// SecurityAttributionUnit, which core does not export.
const SecurityAttributionUnit = extern struct {
    CTRL: microzig.mmio.Mmio(u32),
    TYPE: microzig.mmio.Mmio(u32),
    RNR: microzig.mmio.Mmio(u32),
    RBAR: microzig.mmio.Mmio(u32),
    RLAR: microzig.mmio.Mmio(u32),
};
const sau: *volatile SecurityAttributionUnit = @ptrFromInt(0xe000edd0);
var stack: [1024]u32 align(8) = undefined;
var grant: u32 = 0;
var fault: u32 = 0;
var fault_cfsr: u32 = 0;
var fault_bfar: u32 = 0;
var fault_pc: u32 = 0;
var fault_return: u32 = 0;
fn fault_entry() callconv(.naked) noreturn {
    asm volatile (
        \\mov r0, lr
        \\b %[handler]
        :
        : [handler] "X" (&capture_fault),
    );
}
fn capture_fault(exc_return: u32) callconv(.c) noreturn {
    fault_cfsr = scb.CFSR.raw;
    fault_bfar = scb.BFAR;
    const sp = asm volatile ("mrs %[sp], msp_ns"
        : [sp] "=r" (-> u32),
    );
    // Core-register frame layout, as in pico-sdk ns-alpha secure.c
    // secure_hardfault_handler; the fixture payload uses MSP_NS.
    fault_pc = if (sp >= 0x20040000 and sp <= 0x2007efe0) @as(*volatile u32, @ptrFromInt(sp + 24)).* else 0;
    fault_return = exc_return;
    @atomicStore(u32, &fault, 1, .release);
    while (true) asm volatile ("wfe");
}
fn trampoline() void {
    // All per-core security state is written here, on core 1.
    sau.CTRL.write_raw(0);
    for (0..8) |i| {
        sau.RNR.write_raw(@intCast(i));
        sau.RBAR.write_raw(if (i == 0) 0x20040000 else 0);
        sau.RLAR.write_raw(if (i == 0) 0x2007ffe1 else 0);
    }
    sau.CTRL.write_raw(1);
    scb.NSACR = @atomicLoad(u32, &grant, .acquire);
    scb_ns.CPACR.write_raw(0);
    scb_ns.VTOR = 0x20040000;
    scb.AIRCR.write_raw(0x05fa0000);
    scb.SHCSR.write_raw(0);
    scb_ns.SHCSR.write_raw(0);
    asm volatile (
        \\dsb
        \\isb
        \\msr msp_ns, %[sp]
        \\bxns %[entry]
        :
        : [sp] "r" (@as(u32, 0x2007f000)),
          [entry] "r" (@as(u32, 0x20040000)),
        : .{ .memory = true });
    unreachable;
}
/// Holds core 1 off, then leaves it in the bootrom's launch wait, the state the
/// rest of the firmware and a ROM reboot expect (rp2350-non-secure.md, Core).
fn reset_core1() void {
    hal.hw.set_alias(chip.PSM).FRCE_OFF.write(.{ .PROC1 = 1 });
    const off_by = now() + 100_000;
    while (chip.PSM.FRCE_OFF.read().PROC1 != 1 and now() < off_by) {}
    hal.hw.clear_alias(chip.PSM).FRCE_OFF.write(.{ .PROC1 = 1 });
}

const Core1Fpu = enum(u32) { pending, pass, wrong_state, wrong_result };
var core1_fpu: Core1Fpu = .pending;
var dividend: f32 = 1;

/// The state `launch_core1_with_stack` gives core 1, and one FPU division.
fn check_core1_fpu() void {
    const fpu = microzig.cpu.peripherals.fpu;
    const fpccr = fpu.FPCCR.read();
    const control = asm volatile ("mrs %[value], control"
        : [value] "=r" (-> u32),
    );
    const state_ok = fpccr.ASPEN == 1 and fpccr.LSPEN == 1 and fpccr.LSPACT == 0 and fpu.FPDSCR == 0 and control & 4 == 0;
    const third = @as(*volatile f32, &dividend).* / 3;
    const result: Core1Fpu = if (!state_ok)
        .wrong_state
    else if (@as(u32, @bitCast(third)) != 0x3eaa_aaab)
        .wrong_result
    else
        .pass;
    @atomicStore(Core1Fpu, &core1_fpu, result, .release);
    while (true) asm volatile ("wfe");
}

fn run_core1_fpu(owner: cdc_write.Identity) bool {
    reset_core1();
    defer reset_core1();
    @atomicStore(Core1Fpu, &core1_fpu, .pending, .release);
    hal.multicore.launch_core1_with_stack(check_core1_fpu, &stack);
    const deadline = now() + 500_000;
    while (@atomicLoad(Core1Fpu, &core1_fpu, .acquire) == .pending and now() < deadline) device.poll(&controller);
    const result = @atomicLoad(Core1Fpu, &core1_fpu, .acquire);
    _ = emit(owner, "INFO case=core1_fpu result={t}", .{result});
    return result == .pass;
}

const cases = [_][]const u8{ "init_default", "init_granted", "no_dcp", "no_fpu" };
fn run_case(owner: cdc_write.Identity, index: usize) bool {
    // Stop before overwriting RAM or shared records (§3.1.2).
    hal.hw.set_alias(chip.PSM).FRCE_OFF.write(.{ .PROC1 = 1 });
    const stopped_by = now() + 100_000;
    while (chip.PSM.FRCE_OFF.read().PROC1 != 1 and now() < stopped_by) {}
    if (chip.PSM.FRCE_OFF.read().PROC1 != 1) return false;
    @memcpy(@as([*]u8, @ptrFromInt(0x20040000))[0..payload.len], payload);
    shared.mailbox.* = .{ .magic = shared.magic, .case = @intCast(index), .status = 0, .detail = @splat(0), .cpacr = 0, .nsacr = 0 };
    @atomicStore(u32, &fault, 0, .monotonic);
    @atomicStore(u32, &grant, switch (index) {
        2 => 0xc00,
        3 => 0x10,
        else => 0xc10,
    }, .release);
    if (chip.ACCESSCTRL.WATCHDOG.raw & 2 != 0 or chip.ACCESSCTRL.RESETS.raw & 2 != 0 or chip.ACCESSCTRL.CLOCKS.raw & 2 != 0) return false;
    const divider = chip.CLOCKS.CLK_PERI_DIV.raw;
    if (index == 1) {
        // ACCESSCTRL password and NSP: RP2350 §10.6.3.
        chip.ACCESSCTRL.WATCHDOG.write_raw(0xacce0000 | chip.ACCESSCTRL.WATCHDOG.raw | 2);
        chip.ACCESSCTRL.RESETS.write_raw(0xacce0000 | chip.ACCESSCTRL.RESETS.raw | 2);
        chip.ACCESSCTRL.CLOCKS.write_raw(0xacce0000 | chip.ACCESSCTRL.CLOCKS.raw | 2);
        chip.ACCESSCTRL.SPI1.write_raw(0xacce0000 | chip.ACCESSCTRL.SPI1.raw | 2);
        hal.watchdog.apply(.{ .duration_us = 5_000_000, .pause_during_debug = true });
        hal.resets.reset_block(hal.resets.Mask.only(.spi1));
        chip.CLOCKS.CLK_PERI_DIV.write_raw(0x20000);
    }
    defer {
        reset_core1();
        if (index == 1) {
            chip.ACCESSCTRL.CFGRESET.write_raw(0xacce0001);
            hal.watchdog.disable();
            hal.resets.unreset_block_wait(hal.resets.Mask.only(.spi1));
            chip.CLOCKS.CLK_PERI_DIV.write_raw(divider);
        }
    }
    hal.multicore.launch_core1_with_stack(trampoline, &stack);
    const deadline = now() + 500_000;
    while (shared.mailbox.status == 0 and @atomicLoad(u32, &fault, .acquire) == 0 and now() < deadline) device.poll(&controller);
    hal.hw.set_alias(chip.PSM).FRCE_OFF.write(.{ .PROC1 = 1 });
    asm volatile ("dmb" ::: .{ .memory = true });
    if (@atomicLoad(u32, &fault, .acquire) != 0) {
        const cpacr = shared.mailbox.cpacr;
        _ = emit(owner, "INFO case={s} route=secure_hardfault cfsr={x} bfar={x} pc={x} exc_return={x} cpacr_ns={x} nsacr_ns={x}", .{ cases[index], fault_cfsr, fault_bfar, fault_pc, fault_return, cpacr, shared.mailbox.nsacr });
        // A withheld NSACR grant is a Secure NOCP UsageFault (CFSR bit 19)
        // in the payload, while the payload's recorded CPACR_NS still shows
        // the denied coprocessor enabled (rp2350-non-secure.md, N3).
        const denied_bits: u32 = if (index == 2) 0x300 else 0xf00000;
        return index >= 2 and fault_cfsr == 1 << 19 and fault_pc >= 0x20040000 and fault_pc < 0x2007f000 and
            cpacr & denied_bits == denied_bits;
    }
    if (shared.mailbox.status == 0) {
        _ = emit(owner, "INFO case={s} route=timeout", .{cases[index]});
        return false;
    }
    var detail: [64]u8 = undefined;
    for (0..64) |i| detail[i] = shared.mailbox.detail[i];
    const message = std.mem.sliceTo(&detail, 0);
    _ = emit(owner, "INFO case={s} status={} cpacr_ns={x} nsacr_ns={x} route=payload detail={s}", .{ cases[index], shared.mailbox.status, shared.mailbox.cpacr, shared.mailbox.nsacr, message });
    if (index >= 2) return false;
    if (index == 0 and shared.mailbox.nsacr != 0) return false;
    if (index == 1 and (chip.WATCHDOG.CTRL.read().ENABLE != 1 or chip.RESETS.RESET.read().SPI1 != 1 or chip.CLOCKS.CLK_PERI_DIV.raw != 0x20000)) return false;
    return shared.mailbox.status == 1;
}
fn run_all(owner: cdc_write.Identity) void {
    var passed: usize = 0;
    // Secure and separate from the cases: an FPU context live in the trampoline
    // would change what they test.
    const fpu_ok = run_core1_fpu(owner);
    if (fpu_ok) passed += 1;
    if (!emit(owner, "TEST core1_fpu {s} observed", .{if (fpu_ok) "PASS" else "FAIL"})) return;
    for (cases, 0..) |name, i| {
        const ok = run_case(owner, i);
        if (ok) passed += 1;
        if (!emit(owner, "TEST {s} {s} observed", .{ name, if (ok) "PASS" else "FAIL" })) return;
    }
    _ = emit(owner, "SUMMARY pass={} fail={} skip=0 board={s}", .{ passed, cases.len + 1 - passed, board });
}
pub fn main() void {
    device = .init();
    while (true) {
        device.poll(&controller);
        if (controller.drivers()) |drivers| {
            usb_ready = true;
            var buf: [64]u8 = undefined;
            const len = drivers.serial.read(&buf);
            const owner = cdc_write.identity(&controller) orelse continue;
            for (buf[0..len]) |command| {
                switch (command) {
                    'i' => _ = emit(owner, "BOARD {s} chip=RP2350 package=RP2350A arch=arm suite=non_secure", .{board}),
                    'r' => run_all(owner),
                    'b' => boot_select(),
                    else => {},
                }
                // A command that polled across a reopen ends the batch: the rest was typed
                // into the old terminal.
                if (!cdc_write.Identity.eql(cdc_write.identity(&controller), owner)) break;
            }
        }
    }
}
