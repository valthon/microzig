//! P4 Function-EV-Board v1.4 uses the UART0 bridge at 115200 baud.
//! All other boards use USB Serial/JTAG. Boot and '?' print
//! FAULT chip=... reset=... marker=... and wait for a command.
//! The marker is 0xfa170000 plus the last fault command byte.
//! On CLIC, compare the low 12 cause bits. Upper bits also hold saved state.
//! a: mcause 00000005 (load access fault). b: mcause 00000002 (illegal).
//! c: mcause with interrupt bit set, line 9 (CLIC uses its matrix ID).
//! d: panic: bench. e: mcause 00000002 with x2 at the stack limit.
//! f: mcause 00000002 and interrupt stack. g: mcause 00000002 with cache off.
//! h: no report, software reset. i: no report, watchdog reset.
//! j: mcause 00000002 then watchdog reset. k: only panic: bench.
//! l: panic: bench then watchdog reset while logging. With halt, stays there.
//! m/n (C6): mcause 00000002 then software/watchdog reset respectively.
//! o: like c, from an interrupt that the logger lets in during a panic.
//! no_panic replaces d/k/l/o with mcause 00000002. Halt never requests reset.
const std = @import("std");
const mz = @import("microzig");
const options = @import("fault_options");
const hal = mz.hal;
const chip = hal.compatibility.chip;
const console = if (chip == .esp32_p4) mz.board.console else hal.usb_serial_jtag;
const irq = mz.cpu.interrupt;
const software = hal.system.CPU_Interrupt.cpu_interrupt_0;

pub const panic = if (options.no_panic) std.debug.no_panic else mz.panic;
pub const std_options = mz.std_options(.{ .logFn = log });
pub const microzig_options: mz.Options = .{
    .cpu = .{ .on_fatal = if (options.halt) .halt else .restart, .interrupt_stack = .{ .enable = true, .size = 4096 } },
    .interrupts = .{ .interrupt8 = .{ .c = handler } },
};
pub var esp_fault_injection: u8 = 0;
var task_stack: [1024]u8 align(16) = undefined;

comptime {
    mz.export_startup();
}

fn log(comptime level: std.log.Level, comptime scope: @TypeOf(.EnumLiteral), comptime format: []const u8, args: anytype) void {
    console.logger.log(level, scope, format, args);
    if (esp_fault_injection == 'k') @panic("nested");
    if (esp_fault_injection == 'o') irq.enable_interrupts();
    if (esp_fault_injection == 'l') while (true) asm volatile ("");
}

fn handler(_: *mz.cpu.TrapFrame) callconv(.c) void {
    software.set_pending(false);
    asm volatile ("unimp");
}

// ESP-IDF v6.1.1 components/esp_rom/<chip>/ld/<chip>.rom.ld,
// Cache_Disable_ICache (P4/S31 Cache_Disable_L1_CORE0_ICache).
noinline fn cache_off() linksection(".ram_text") void {
    irq.disable_interrupts();
    const disable: *const fn () callconv(.c) u32 = @ptrFromInt(switch (chip) {
        .esp32_c3 => 0x4000051c,
        .esp32_c6 => 0x40000690,
        .esp32_h2 => 0x40000664,
        .esp32_p4 => 0x4fc004d0,
        .esp32_s31 => 0x2f80068c,
    });
    _ = disable();
    asm volatile ("unimp");
}

fn dirty_lp() void {
    // ESP-IDF v6.1.1 soc/esp32c6/register/soc/{pmu,lp_clkrst,lp_io,
    // lp_aon,lp_apm}_reg.h. Exercise reset with non-default LP state.
    const p = mz.chip.peripherals;
    inline for (.{
        &p.PMU.HP_ACTIVE_BACKUP_CLK,
        &p.PMU.HP_MODEM_HP_REGULATOR1,
        &p.LP_CLKRST.CLK_TO_HP,
        &p.LP_AON.STORE8,
        &p.LP_IO.GPIO6,
        &p.LP_APM.REGION2_ADDR_END,
    }, .{ 0x600b0020, 0x600b0060, 0x600b0420, 0x600b1020, 0x600b2060, 0x600b3820 }) |reg, address| {
        comptime std.debug.assert(@intFromPtr(reg) == address);
        reg.write_raw(0x40812c98);
    }
    comptime std.debug.assert(@intFromPtr(&p.PMU.HP_SLEEP_LP_REGULATOR1) == 0x600b00a0);
    p.PMU.HP_SLEEP_LP_REGULATOR1.write_raw(0x40000000);
}

fn banner(reset: u32, marker: u32) void {
    std.log.err("FAULT chip={s} reset={x} marker={x}", .{ mz.config.chip_name, reset, marker });
}

pub fn main() void {
    if (chip == .esp32_p4 or chip == .esp32_s31) {
        console.init() catch |err| {
            var out = mz.cpu.fault.Console.init();
            out.write_text(@errorName(err));
            out.end();
            while (true) asm volatile ("");
        };
    }
    // IDF v6.1.1 soc/<chip>/include/soc/soc.h SOC_RTC_DRAM_HIGH.
    const marker: *volatile u32 = @ptrFromInt(switch (chip) {
        .esp32_c3 => 0x50001ffc,
        .esp32_c6 => 0x50003ffc,
        .esp32_h2 => 0x50000ffc,
        .esp32_p4 => 0x5010fffc,
        .esp32_s31 => 0x2e007ffc,
    });
    // IDF v6.1.1 components/esp_rom/<chip>/ld/<chip>.rom.ld.
    const reason: *const fn (c_int) callconv(.c) u32 = @ptrFromInt(switch (chip) {
        .esp32_p4 => 0x4fc00018,
        .esp32_s31 => 0x2f800018,
        else => 0x40000018,
    });
    const reset = reason(0);
    const boot_marker = marker.*;
    banner(reset, boot_marker);
    while (true) {
        var input: [1]u8 = undefined;
        const count = if (chip == .esp32_p4 and mz.board.console_kind == .uart0)
            hal.uart.instance.num(0).try_read(&input) catch |err| {
                // Discard the damaged frame and clear latched RX errors.
                console.init() catch |init_err| @panic(@errorName(init_err));
                std.log.err("UART0: {s}", .{@errorName(err)});
                continue;
            }
        else
            console.read(&input);
        if (count == 0) continue;
        const cmd = input[0];
        if (cmd == '?') {
            banner(reset, boot_marker);
            continue;
        }
        if (cmd < 'a' or cmd > 'o') continue;
        if (chip != .esp32_c6 and (cmd == 'm' or cmd == 'n')) continue;
        marker.* = 0xfa170000 | @as(u32, cmd);
        esp_fault_injection = cmd;
        switch (cmd) {
            'a' => asm volatile ("lw t0, 0(zero)" ::: .{ .t0 = true }),
            'c', 'f', 'o' => {
                const slot: mz.cpu.Interrupt = if (cmd == 'f') .interrupt8 else .interrupt9;
                if (cmd == 'o') irq.disable_interrupts();
                irq.map(software.source(), slot);
                irq.set_priority(slot, .lowest);
                irq.enable(slot);
                if (cmd == 'o') {
                    software.set_pending(true);
                    @panic("bench");
                }
                irq.enable_interrupts();
                software.set_pending(true);
                while (true) asm volatile ("");
            },
            'd', 'k', 'l' => @panic("bench"),
            'e' => asm volatile ("la sp, %[base]\nunimp"
                :
                : [base] "i" (&task_stack),
            ),
            'g' => cache_off(),
            'm', 'n' => if (chip == .esp32_c6) dirty_lp(),
            else => {},
        }
        asm volatile ("unimp");
    }
}
