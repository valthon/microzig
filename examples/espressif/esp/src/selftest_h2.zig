const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const irq = microzig.cpu.interrupt;
const csr = microzig.cpu.csr;

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{});
pub const microzig_options: microzig.Options = .{
    // The raw verdict sender must work even when SYSTIMER failed.
    .hal = .{ .usb_serial_jtag_log_hold_size = 0 },
    .interrupts = .{ .interrupt10 = .{ .c = gpio_interrupt } },
};
comptime {
    microzig.export_startup();
}

// ESP32-H2-MINI-1/MINI-1U datasheet v1.6 §3.2 and the ESP32-H2 datasheet v1.3
// §§2.3.1–2.3.3, 3 list IO10/11 outside the strapping, flash and USB pins.
const gpio_pad = hal.gpio.num(10);
const uart_pad = hal.gpio.num(11);
const diagnostic_poll_limit = 1_000_000;
const gpio_vector = .interrupt10;
const no_gpio_delivery = std.math.maxInt(u32);
// The foreground sets the start cycle with interrupts masked before driving the pad.
var gpio_start: std.atomic.Value(u32) = .init(0);
var gpio_delivery_cycles: std.atomic.Value(u32) = .init(no_gpio_delivery);

fn gpio_interrupt(_: *microzig.cpu.TrapFrame) callconv(.c) void {
    const entry = csr.mpccr.read_raw();
    if (!gpio_pad.interrupt_status()) return;
    irq.disable(gpio_vector);
    gpio_pad.clear_interrupt();
    gpio_delivery_cycles.store(entry -% gpio_start.load(.monotonic), .monotonic);
}

fn gpio_readback() bool {
    gpio_pad.put(0);
    gpio_pad.apply(.{ .output_enable = true, .input_enable = true });
    defer gpio_pad.apply(.{});
    return sample_pin(0) and sample_pin(1) and sample_pin(0);
}

fn sample_pin(level: u1) bool {
    gpio_pad.put(level);
    for (0..1024) |_| {
        if (gpio_pad.read() == level) return true;
    }
    return false;
}

fn gpio_irq_cycles(gpio_budget: u32) ?u32 {
    {
        defer {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            irq.disable(gpio_vector);
            irq.map(.gpio, null);
            gpio_pad.set_interrupt_enabled(false);
            gpio_pad.set_interrupt_type(.disabled);
            gpio_pad.clear_interrupt();
            gpio_pad.apply(.{});
        }

        {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            irq.disable(gpio_vector);
            // ESP32-H2 TRM v1.2 §§6.18.1, 9.4: PINn.INT_ENA gates each
            // pin's contribution to the shared maskable GPIO source. The
            // standalone test owns that source, including unbonded GPIOs.
            for (0..hal.gpio.pin_count) |index| {
                const pin: hal.gpio.Pin = @fromBackingInt(@as(u5, @intCast(index)));
                pin.set_interrupt_enabled(false);
            }
            gpio_pad.set_interrupt_type(.disabled);

            gpio_pad.put(0);
            gpio_pad.apply(.{ .output_enable = true, .input_enable = true });
            if (!sample_pin(0)) return null;
            // ESP32-H2 TRM v1.2 §§6.18.1, 9.4. Clear the latch with its
            // trigger disabled so a retained level trigger cannot reassert it.
            gpio_pad.clear_interrupt();
            if (gpio_pad.interrupt_status()) return null;
            gpio_delivery_cycles.store(no_gpio_delivery, .monotonic);

            gpio_pad.set_interrupt_type(.rising_edge);
            irq.set_type(gpio_vector, .level);
            irq.set_priority(gpio_vector, .highest);
            irq.map(.gpio, gpio_vector);
            gpio_pad.set_interrupt_enabled(true);
            if (gpio_pad.interrupt_status()) return null;
            irq.enable(gpio_vector);
            gpio_start.store(csr.mpccr.read_raw(), .monotonic);
            gpio_pad.put(1);
        }

        const start = gpio_start.load(.monotonic);
        for (0..gpio_budget) |_| {
            if (gpio_delivery_cycles.load(.monotonic) != no_gpio_delivery or
                csr.mpccr.read_raw() -% start >= gpio_budget) break;
        }
    }
    const cycles = gpio_delivery_cycles.load(.monotonic);
    return if (cycles == no_gpio_delivery) null else cycles;
}

fn uart1_loopback() (hal.uart.ConfigError || hal.uart.Error || error{DataMismatch})!void {
    const uart = hal.uart.instance.num(1);
    try uart.init(.{});
    uart.connect_pins(.{ .tx = uart_pad, .rx = uart_pad });
    defer uart_pad.apply(.{});

    const tx = [_]u8{ 0x55, 0x00, 0xff, 0xa5 };
    var rx: [tx.len]u8 = undefined;
    if (uart.try_write(&tx) != tx.len) return error.Timeout;
    var received: usize = 0;
    for (0..diagnostic_poll_limit) |_| {
        received += try uart.try_read(rx[received..]);
        if (received == rx.len and uart.is_tx_idle()) {
            if (!std.mem.eql(u8, &tx, &rx)) return error.DataMismatch;
            return;
        }
    }
    return error.Timeout;
}

// ESP-IDF v6.1.1 esp_system/port/soc/esp32h2/Kconfig.cpu and ESP32-H2
// TRM v1.2 §7.2.4.1 give the default CPU and maximum AHB/APB rates.
const expected_cpu_hz = 96_000_000;
const expected_apb_hz = 32_000_000;
const cycles_per_us = expected_cpu_hz / 1_000_000;
const reference_us = 100_000;
const tolerance_us = 100;

// ESP-IDF v6.1.1 esp32h2.rom.version.ld locates this word. Espressif
// esp-rom-elfs 20241011 esp32h2_rev0_rom.elf stores 0x10, the H2 ID in
// ESP-IDF v6.1.1 bootloader_support/include/esp_app_format.h.
extern const _rom_chip_id: u32;

fn wait_cpu_cycles(budget: u32) bool {
    const start = csr.mpccr.read_raw();
    for (0..budget) |_| {
        if (csr.mpccr.read_raw() -% start >= budget) return true;
    }
    return false;
}

fn systimer_elapsed_us() ?u64 {
    // ESP-IDF v6.1.1 esp_hal_systimer/esp32h2/include/hal/systimer_ll.h
    // selects XTAL with 0. Use that independent source for the CPU check.
    const source = microzig.chip.peripherals.PCR.SYSTIMER_FUNC_CLK_CONF.read();
    if (source.SYSTIMER_FUNC_CLK_SEL != 0 or source.SYSTIMER_FUNC_CLK_EN == 0) return null;
    const start = @backingInt(hal.time.get_time_since_boot());
    if (!wait_cpu_cycles(reference_us * cycles_per_us)) return null;
    const end = @backingInt(hal.time.get_time_since_boot());
    return end -% start;
}

// ESP32-H2 TRM v1.2 §33.3.2: full CDC packets are committed automatically.
// Own the TX FIFO and resume at the next unsent byte after a stalled attempt.
fn send_report(report: []const u8) usize {
    const usb = hal.usb_serial_jtag;
    var offset: usize = 0;
    for (0..diagnostic_poll_limit) |_| {
        if (offset == report.len) return offset;
        // tx_fifo_full() reads SYSTIMER, which this image checks, and would
        // stretch the poll limit.
        if (microzig.chip.peripherals.USB_DEVICE.EP1_CONF.read().SERIAL_IN_EP_DATA_FREE == 0) continue;
        const packet = report[offset..][0..@min(64, report.len - offset)];
        for (packet) |byte| usb.tx_fifo_write(byte);
        if (packet.len < 64) usb.tx_fifo_flush();
        offset += packet.len;
    }
    if (offset < report.len) usb.tx_fifo_flush();
    return offset;
}

fn record_verdict(output: *std.Io.Writer, comptime name: []const u8, ok: bool, comptime format: []const u8, args: anytype) std.Io.Writer.Error!usize {
    try output.print("SELFTEST h2 " ++ name ++ " {s}" ++ format ++ "\r\n", .{if (ok) @as([]const u8, "PASS") else "FAIL"} ++ args);
    return @intFromBool(ok);
}

pub fn main() void {
    // ESP32-H2 TRM v1.2 §1.5.2, MPCER/MPCMR/MPCCR.
    csr.mpcmr.write(.{ .count_en = 0, .count_sat = 0 });
    csr.mpcer.write(.{ .cycle = 1 });
    csr.mpccr.write_raw(0);
    csr.mpcmr.write(.{ .count_en = 1, .count_sat = 0 });

    var buffer: [1024]u8 = undefined;
    var output = std.Io.Writer.fixed(&buffer);
    const report = if (collect_verdicts(&output)) |_|
        output.buffered()
    else |_|
        "\r\nSELFTEST h2 report FAIL formatting overflow\r\n";

    var offset: usize = 0;
    while (true) {
        offset += send_report(report[offset..]);
        if (offset == report.len) offset = 0;
        _ = wait_cpu_cycles(1_000_000 * cycles_per_us);
    }
}

fn collect_verdicts(output: *std.Io.Writer) std.Io.Writer.Error!void {
    try output.writeAll("\r\n");
    const rev = hal.efuse.revision();
    const chip_id = @as(*const volatile u32, &_rom_chip_id).*;
    // ESP-IDF v6.1.1 efuse/esp32h2/esp_efuse_table.csv puts the wafer fields
    // at block 1 bits 117:118 (major) and 114:116 (minor). Decode word 3 independently.
    const raw_revision = microzig.chip.peripherals.EFUSE.RD_MAC_SYS_3.raw;
    const major = (raw_revision >> 21) & 0x03;
    const minor = (raw_revision >> 18) & 0x07;
    // ESP-IDF v6.1.1 esp_hw_support/port/esp32h2/Kconfig.hw_support supports
    // wafer revisions from v0.0 through v1.99.
    const revision_valid = major * 100 + minor <= 199 and rev.major == major and rev.minor == minor;
    const mac = hal.efuse.read_mac();
    const mac_valid = mac[0] & 1 == 0 and !std.mem.allEqual(u8, &mac, 0);
    const mac_hex = std.fmt.bytesToHex(mac, .upper);
    const expected_chip_id = @backingInt(hal.esp_image.ChipId.esp32_h2);
    var pass = try record_verdict(output, "identity", chip_id == expected_chip_id and revision_valid and mac_valid, " chip_id=0x{x} revision=v{d}.{d} mac={s}", .{
        chip_id, rev.major, rev.minor, &mac_hex,
    });
    const frequencies = hal.clocks.read_frequencies();
    const cpu = if (frequencies) |f| f.cpu_clk_freq else 0;
    const apb = if (frequencies) |f| f.apb_clk_freq else 0;
    const cpu_ok = cpu == expected_cpu_hz;
    pass += try record_verdict(output, "cpu_clock", cpu_ok, " hz={d}", .{cpu});
    pass += try record_verdict(output, "apb_clock", apb == expected_apb_hz, " hz={d}", .{apb});
    const crypto_clock = microzig.chip.peripherals.PCR.SEC_CONF.read().SEC_CLK_SEL;
    pass += try record_verdict(output, "crypto_clock", crypto_clock == .pll_f96m, " source={s}", .{@tagName(crypto_clock)});

    const elapsed = if (cpu_ok) systimer_elapsed_us() else null;
    const timebase_ok = if (elapsed) |us| us >= reference_us - tolerance_us and us <= reference_us + tolerance_us else false;
    pass += try record_verdict(output, "systimer", timebase_ok, " elapsed_us={?d}", .{elapsed});
    pass += try record_verdict(output, "gpio_readback", gpio_readback(), "", .{});
    const gpio_budget = 10_000 * (cpu / 1_000_000);
    const delivery = if (timebase_ok) gpio_irq_cycles(gpio_budget) else null;
    const delivered_on_time = if (delivery) |cycles| cycles != 0 and cycles < gpio_budget else false;
    pass += try record_verdict(output, "gpio_interrupt", delivered_on_time, " cycles={?d} timebase_ok={}", .{ delivery, timebase_ok });
    // UART.init() reads SYSTIMER for its REG_UPDATE deadline, so run it only on a verified timebase.
    if (!timebase_ok) {
        pass += try record_verdict(output, "uart1_loopback", false, " timebase_ok=false", .{});
    } else if (uart1_loopback()) |_| {
        pass += try record_verdict(output, "uart1_loopback", true, "", .{});
    } else |err| {
        pass += try record_verdict(output, "uart1_loopback", false, " {s}", .{@errorName(err)});
    }

    try output.print("SELFTEST h2 DONE pass={d} fail={d}\r\n", .{ pass, 8 - pass });
}
