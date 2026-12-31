const std = @import("std");
const mz = @import("microzig");
const root = @import("root");
const policy = @import("fault_policy.zig");
const chip = @import("cpu-config").chip;
const p = mz.chip.peripherals;
const restart = policy.restarts(mz.options.cpu.on_fatal);
const bench = @hasDecl(root, "esp_fault_injection");
const usb = if (chip == .esp32_p4) p.P4_USB_DEVICE else p.USB_DEVICE;
const uart = p.UART0;

// ESP-IDF v6.1.1 components/esp_rom/<chip>/ld/<chip>.rom.ld.
extern fn ets_delay_us(us: u32) callconv(.c) void;
noinline fn wait_once(budget: *policy.Budget) linksection(".ram_text") bool {
    if (!budget.take()) return false;
    const wait: *const fn (u32) callconv(.c) void = switch (chip) {
        .esp32_p4 => @ptrFromInt(0x4fc0003c),
        .esp32_s31 => @ptrFromInt(0x2f80003c),
        else => &ets_delay_us,
    };
    wait(100);
    return true;
}

// ESP-IDF v6.1.1 soc/<chip>/register/soc/{rtc_cntl,lp_wdt,rtc_wdt}_reg.h,
// CONFIG0: RESET_RTC, maximum CPU and system pulse lengths, flash boot mode
// (cleared by the bootloader), PROCPU reset. H2 has a separate CONFIG5.
const c3 = chip == .esp32_c3;
const config = if (c3) &p.RTC_CNTL.WDTCONFIG0 else &p.LP_WDT.CONFIG0;
const hold = if (c3) &p.RTC_CNTL.WDTCONFIG1 else &p.LP_WDT.CONFIG1;
const feed = if (c3) &p.RTC_CNTL.WDTFEED else &p.LP_WDT.FEED;
const protect = if (c3) &p.RTC_CNTL.WDTWPROTECT else &p.LP_WDT.WPROTECT;
const enable = (4 << 28) | (7 << 16) | (7 << 13) | (1 << 12) | (1 << 11);
const key = 0x50d83aa1;

// ESP-IDF v6.1.1 rtc_cntl_reg.h OPTIONS0, lp_aon_reg.h SYS_CFG,
// lp_system_reg.h SYS_CTRL. The reset bit is a write strobe.
const reset = switch (chip) {
    .esp32_c3 => &p.RTC_CNTL.OPTIONS0,
    .esp32_c6, .esp32_h2 => &p.LP_AON.SYS_CFG,
    else => &p.LP_SYS.SYS_CTRL,
};
const request = if (chip == .esp32_p4 or chip == .esp32_s31) 2 else 1 << 31;

noinline fn arm() linksection(".ram_text") void {
    @setRuntimeSafety(false);
    if (!restart) return;
    // IDF v6.1.1 clk_tree_defs.h and esp_hal_wdt/{lpwdt,rwdt}_ll.h,
    // stage zero scales HOLD by 2^(1 + WDT_DELAY_SEL).
    const source: u3 = switch (chip) {
        .esp32_c3 => p.RTC_CNTL.CLK_CONF.read().ANA_CLK_RTC_SEL,
        .esp32_p4 => p.LP_AON_CLKRST.LP_AONCLKRST_LP_CLK_CONF.read().LP_AONCLKRST_SLOW_CLK_SEL,
        .esp32_s31 => p.LP_AON_CLKRST.LP_AONCLKRST_ROOT_CLK_CONF.read().LP_AONCLKRST_SLOW_CLK_SEL,
        else => p.LP_CLKRST.LP_CLK_CONF.read().SLOW_CLK_SEL,
    };
    // P4 uses the v3 SVD. IDF hw_ver1/soc/efuse_reg.h instead has
    // WDT_DELAY_SEL at [17:16], including the bit below the v3 field.
    const delay: u2 = if (chip == .esp32_p4 and @import("esp32_p4.zig").threshold_access == .mmio)
        @truncate(p.EFUSE.RD_REPEAT_DATA1.raw >> 16)
    else
        p.EFUSE.RD_REPEAT_DATA1.read().WDT_DELAY_SEL;
    protect.write_raw(key);
    config.write_raw(0);
    asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
    if (chip == .esp32_h2) p.LP_WDT.CONFIG5.write_raw(0);
    hold.write_raw(policy.watchdog_hold(c3, source, delay));
    feed.write_raw(1 << 31);
    asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
    config.write_raw(enable);
    protect.write_raw(0);
}

fn target(comptime stage: policy.Stage) @TypeOf(&entry) {
    return policy.vector(stage, &entry, &last_resort, &stopped);
}

inline fn install(comptime stage: policy.Stage) void {
    const next = comptime target(stage);
    mz.cpu.csr.mtvec.write_raw(@intFromPtr(next));
}

pub inline fn begin(comptime stage: policy.Stage) void {
    asm volatile ("csrci mstatus, 8" ::: .{ .memory = true });
    if (policy.nested(mz.cpu.csr.mtvec.read_raw(), @intFromPtr(&entry), @intFromPtr(&last_resort))) finish();
    install(stage);
    arm();
}

// The top 144 bytes hold x1..x31 and the four trap CSRs. The remainder
// is exclusively for the reporter and the ROM delay.
var stack: [1024]u8 align(16) linksection(".bss.fault_stack") = undefined;

pub fn entry() align(policy.vector_alignment) linksection(".ram_text") callconv(.naked) void {
    const save = comptime blk: {
        var code: []const u8 = "";
        for (1..32) |i| if (i != 2) {
            code = code ++ std.fmt.comptimePrint("sw x{d}, {d}(sp)\n", .{ i, 4 * i });
        };
        break :blk code;
    };
    // Without CLIC, an interrupt enters at mtvec + 4 * ID (C6 TRM v1.2 section 1.6.3). The vector is
    // here while a panic logs, and an application's logger may unmask interrupts.
    const slots = if (chip == .esp32_p4 or chip == .esp32_s31) "" else
        \\.option push
        \\.option norvc
        \\.option norelax
        \\.rept 32
        \\j 1f
        \\.endr
        \\.option pop
        \\1:
        \\
    ;
    asm volatile (slots ++
            \\csrw mscratch, sp
            \\la sp, %[top]
            \\
        ++ save ++
            \\la t0, %[last]
            \\csrw mtvec, t0
            \\csrr t0, mscratch
            \\sw t0, 8(sp)
            \\csrr t0, mcause
            \\sw t0, 128(sp)
            \\csrr t0, mepc
            \\sw t0, 132(sp)
            \\csrr t0, mtval
            \\sw t0, 136(sp)
            \\csrr t0, mstatus
            \\sw t0, 140(sp)
            \\mv a0, sp
            \\j %[report]
        :
        : [top] "i" (stack[stack.len - 144 ..].ptr),
          [last] "i" (comptime target(.trap)),
          [report] "i" (&report),
    );
}

fn stopped() align(policy.vector_alignment) linksection(".ram_text") callconv(.naked) void {
    asm volatile ("1: j 1b");
}

fn last_resort() align(policy.vector_alignment) linksection(".ram_text") callconv(.naked) void {
    asm volatile (
        \\la t0, %[stop]
        \\csrw mtvec, t0
        \\
    ++ (if (restart)
        \\li t0, %[protect]
        \\li t1, %[key]
        \\sw t1, 0(t0)
        \\li t2, %[config]
        \\sw zero, 0(t2)
        \\fence iorw, iorw
        \\
    ++ (if (chip == .esp32_h2) "sw zero, 20(t2)\n" else "") ++
        \\li t1, 68000
        \\sw t1, 4(t2)
        \\li t1, 0x80000000
        \\sw t1, -4(t0)
        \\fence iorw, iorw
        \\li t1, %[enable]
        \\sw t1, 0(t2)
        \\sw zero, 0(t0)
        \\
    ++ (if (bench) "la t0, %[inject]\nlbu t1, 0(t0)\nli t0, 105\nbne t1, t0, 2f\nunimp\n2:\n" else "") ++
        \\li t0, %[reset]
        \\li t1, %[request]
        \\sw t1, 0(t0)
        \\
    else
        "") ++ "1: j 1b"
        :
        : [stop] "i" (comptime target(.last_resort)),
          [protect] "i" (@intFromPtr(protect)),
          [config] "i" (@intFromPtr(config)),
          [enable] "i" (enable),
          [key] "i" (key),
          [reset] "i" (@intFromPtr(reset)),
          [request] "i" (request),
          [inject] "i" (if (bench) &root.esp_fault_injection else 0),
    );
}

pub noinline fn finish() linksection(".ram_text") noreturn {
    asm volatile ("csrci mstatus, 8" ::: .{ .memory = true });
    install(.trap);
    var tx: policy.Budget = .{ .remaining = 500 };
    var in: policy.Budget = .{ .remaining = 500 };
    // IDF v6.1.1 uart_ll_is_tx_idle includes the shift register. After
    // WR_DONE, usb_serial_jtag_reg.h says DATA_FREE waits for a host read.
    while ((uart.STATUS.read().TXFIFO_CNT != 0 or uart.FSM_STATUS.read().ST_UTX_OUT != 0) and wait_once(&tx)) {}
    while (usb.EP1_CONF.read().SERIAL_IN_EP_DATA_FREE == 0 and wait_once(&in)) {}
    if (restart and (!bench or (root.esp_fault_injection != 'j' and root.esp_fault_injection != 'n'))) reset.write_raw(request);
    while (true) asm volatile ("");
}

// ESP-IDF v6.1.1 uart_reg.h FIFO/STATUS and usb_serial_jtag_reg.h EP1/EP1_CONF.
pub const Console = struct {
    tx: policy.Budget = .{},
    in: policy.Budget = .{},

    pub noinline fn init() linksection(".ram_text") Console {
        if (usb.EP1_CONF.read().SERIAL_IN_EP_DATA_FREE == 0) usb.EP1_CONF.write_raw(1);
        return .{};
    }

    pub noinline fn write(self: *Console, byte: u8) linksection(".ram_text") void {
        @setRuntimeSafety(false);
        while (uart.STATUS.read().TXFIFO_CNT >= 128 and wait_once(&self.tx)) {}
        if (uart.STATUS.read().TXFIFO_CNT < 128) uart.FIFO.write_raw(byte);
        while (usb.EP1_CONF.read().SERIAL_IN_EP_DATA_FREE == 0 and wait_once(&self.in)) {}
        if (usb.EP1_CONF.read().SERIAL_IN_EP_DATA_FREE != 0) usb.EP1.write_raw(byte);
    }
    pub noinline fn write_text(self: *Console, bytes: []const u8) linksection(".ram_text") void {
        @setRuntimeSafety(false);
        for (bytes) |b| self.write(b);
    }
    pub noinline fn hex(self: *Console, value: u32) linksection(".ram_text") void {
        @setRuntimeSafety(false);
        var v = value;
        for (0..8) |_| {
            const digit: u8 = @intCast(v >> 28);
            self.write(if (digit < 10) '0' + digit else 'a' - 10 + digit);
            v <<= 4;
        }
    }
    pub noinline fn end(self: *Console) linksection(".ram_text") void {
        self.write('\r');
        self.write('\n');
        usb.EP1_CONF.write_raw(1);
    }
};

// Refer to these objects directly. Passing a comptime slice to a formatter
// also materializes its original flash address in a Debug build.
const label = struct {
    const panic linksection(".data.fault") = "panic at ".*;
    const separator linksection(".data.fault") = ": ".*;
    const cause linksection(".data.fault") = "mcause ".*;
    const pc linksection(".data.fault") = " mepc ".*;
    const value linksection(".data.fault") = " mtval ".*;
    const status linksection(".data.fault") = " mstatus ".*;
    const registers linksection(".data.fault") = "x1-x31".*;
    const interrupt linksection(".data.fault") = "interrupt ".*;
    const stack linksection(".data.fault") = "stack".*;
};

pub inline fn panic_fallback(message: []const u8, address: usize, comptime logs: bool, comptime silent: bool) void {
    if (comptime policy.fallback(logs, silent)) {
        var out = Console.init();
        out.write_text(&label.panic);
        out.hex(address);
        out.write_text(&label.separator);
        out.write_text(message);
        out.end();
    }
}

fn report(regs: *const [36]u32) linksection(".ram_text") callconv(.c) noreturn {
    @setRuntimeSafety(false);
    arm();
    if (bench and (root.esp_fault_injection == 'h' or root.esp_fault_injection == 'i')) asm volatile ("unimp");
    var out = Console.init();
    inline for (.{ &label.cause, &label.pc, &label.value, &label.status }, 32..) |name, i| {
        out.write_text(name);
        out.hex(regs[i]);
    }
    out.end();
    out.write_text(&label.registers);
    for (regs[1..32], 1..) |v, i| {
        out.write(' ');
        out.hex(v);
        if (i % 8 == 7) out.end();
    }
    dump_stack(&out, regs[2]);
    finish();
}

noinline fn dump_stack(out: *Console, sp: usize) linksection(".ram_text") void {
    @setRuntimeSafety(false);
    if (mz.options.cpu.interrupt_stack.enable) {
        const irq = &mz.cpu.interrupt_stack;
        if (sp >= @intFromPtr(irq) and sp < @intFromPtr(irq) + irq.len) out.write_text(&label.interrupt);
    }
    out.write_text(&label.stack);
    // ESP-IDF v6.1.1 soc/<chip>/include/soc/soc.h SOC_DRAM_LOW/HIGH.
    const bounds: [2]usize = switch (chip) {
        .esp32_c3 => .{ 0x3fc80000, 0x3fce0000 },
        .esp32_c6 => .{ 0x40800000, 0x40880000 },
        .esp32_h2 => .{ 0x40800000, 0x40850000 },
        .esp32_p4 => .{ 0x4ff00000, 0x4ffc0000 },
        .esp32_s31 => .{ 0x2f000000, 0x2f080000 },
    };
    for (0..policy.words(sp, bounds[0], bounds[1])) |i| {
        const word: *const volatile u32 = @ptrFromInt(sp + 4 * i);
        out.write(' ');
        out.hex(word.*);
        if (i % 8 == 7) out.end();
    }
    out.end();
}
