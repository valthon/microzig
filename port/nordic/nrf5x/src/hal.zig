const std = @import("std");
const microzig = @import("microzig");

pub const serial_fixture = @import("nrf5x_build_options").serial_fixture;
const Absolute = (if (serial_fixture) serial_test else microzig).drivers.time.Absolute;

pub const ble = if (microzig.options.hal.ble) @import("hal/radio/ble.zig") else struct {};

pub const cc310 = if (compatibility.chip == .nrf52840) @import("hal/cc310.zig") else struct {};
pub const clocks = @import("hal/clocks.zig");
pub const compatibility = @import("hal/compatibility.zig");
pub const ecb = @import("hal/ecb.zig");
pub const gpio = @import("hal/gpio.zig");
pub const gpiote = @import("hal/gpiote.zig");
pub const i2c = @import("hal/i2c.zig");
const ieee802154_impl = @import("hal/radio/ieee802154.zig");
pub const coex_enabled = microzig.options.hal.ble and microzig.options.hal.ieee802154;
pub const ieee802154 = if (microzig.options.hal.ieee802154 and compatibility.chip == .nrf52840)
    ieee802154_impl
else
    struct {};
pub const i2cdma = @import("hal/i2cdma.zig");
pub const nvmc = @import("hal/nvmc.zig");
pub const pdm = @import("hal/pdm.zig");
pub const power = @import("hal/power.zig");
pub const ppi = @import("hal/ppi.zig");
pub const pwm = @import("hal/pwm.zig");
pub const pwm_audio = @import("hal/pwm_audio.zig");
pub const qspi = @import("hal/qspi.zig");
pub const rng = @import("hal/rng.zig");
pub const rtc = @import("hal/rtc.zig");
pub const saadc = @import("hal/saadc.zig");
pub const spim = @import("hal/spim.zig");
pub const temp = @import("hal/temp.zig");
const time_impl = @import("hal/time.zig");
pub const time = if (microzig.options.hal.ble) struct {
    pub const get_time_since_boot = time_impl.get_time_since_boot;
    pub const get_rtc_ticks = time_impl.get_rtc_ticks;
    pub const sleep_ms = time_impl.sleep_ms;
    pub const sleep_us = time_impl.sleep_us;
} else time_impl;
pub const timer = @import("hal/timer.zig");
pub const touch = @import("hal/touch.zig");
pub const uart = @import("hal/uart.zig");
pub const usbd = @import("hal/usbd.zig");
pub const wdt = @import("hal/wdt.zig");
pub const ws2812 = @import("hal/ws2812.zig");
pub const drivers = @import("hal/drivers.zig");
// TODO: interrupts, wifi, nfc, bt, zigbee

const nrf_sdc = if (microzig.options.hal.ble) @import("nrf_sdc") else struct {};

comptime {
    // Firmware builds also instantiate the methods against target register definitions.
    // The BLE glue host test's microzig has no serial peripheral registers.
    const serial_registers = !@hasDecl(microzig, "serial_registers") or microzig.serial_registers;
    if (serial_registers and @hasDecl(microzig, "drivers") and compatibility.chip != .nrf51) {
        _ = &drivers.SPI_Device.write;
        _ = &drivers.SPI_Device.writev;
        _ = &drivers.SPI_Device.read;
        _ = &drivers.SPI_Device.readv;
        _ = &drivers.SPI_Device.datagram_device;
        _ = &drivers.I2C_Device.write_then_read;
        _ = &drivers.I2C_DatagramDevice.datagram_device;
        _ = &i2cdma.I2C.read_blocking;
        _ = &i2cdma.I2C.writev_blocking;
        _ = &i2cdma.I2C.write_then_read_blocking;
    }
}

pub const HAL_Options = struct {
    /// Reserve the nRF52840 RADIO and TIMER3 interrupt vectors for the radio driver.
    ieee802154: bool = false,
    /// Include enhanced IEEE 802.15.4 MAC support when the radio is enabled.
    ieee802154_enhanced: bool = false,
    /// Enable BLE on a target derived with `with_ble`.
    /// Priority 0 belongs to MPSL. With both radios enabled, priority 1 belongs to TIMER3.
    ble: bool = false,
    /// Use CryptoCell for the nRF52840 BLE provider's P-256 jobs.
    cc310_p256: bool = false,
    /// Override the inversion split in a CC310 calibration image.
    cc310_invert_units: ?usize = null,
    /// Combine CryptoCell TRNG bytes with the separate RNG peripheral's bytes.
    cc310_trng: enum { off, harvest, collect } = .off,
    /// Track the CDC host's terminal-ready line for the bench serial reports.
    usb_track_dtr: bool = false,
};

pub const default_interrupts: microzig.cpu.InterruptOptions = interrupts: {
    var handlers: microzig.cpu.InterruptOptions = .{};
    @field(handlers, @tagName(time_impl.rtc_interrupt_line)) = .{ .c = time_impl.rtc_interrupt };
    if (microzig.options.hal.ble) {
        handlers.RADIO = .{ .c = nrf_sdc.MPSL_IRQ_RADIO_Handler };
        handlers.RTC0 = .{ .c = nrf_sdc.MPSL_IRQ_RTC0_Handler };
        handlers.TIMER0 = .{ .c = nrf_sdc.MPSL_IRQ_TIMER0_Handler };
        handlers.CLOCK_POWER = .{ .c = nrf_sdc.MPSL_IRQ_CLOCK_Handler };
        handlers.EGU5_SWI5 = .{ .c = ble.swi5_interrupt };
        handlers.RNG = .{ .c = ble.rng_interrupt };
        handlers.ECB = .{ .c = ble.ecb_interrupt };
        if (coex_enabled) handlers.TIMER3 = .{ .c = ieee802154.timer_interrupt };
    } else if (microzig.options.hal.ieee802154) {
        if (compatibility.chip != .nrf52840) compatibility.unsupported_chip("IEEE 802.15.4");
        handlers.RADIO = .{ .c = ieee802154.radio_interrupt };
        handlers.TIMER3 = .{ .c = ieee802154.timer_interrupt };
    }
    break :interrupts handlers;
};

pub fn init() void {
    if (!microzig.options.hal.ble) time_impl.init();
}

pub const DMA_Mode = enum { spim, twim, twi };

pub const DMA_Stop = struct {
    mode: DMA_Mode,
    // Staged SPIM calls lend this stationary buffer to the pending STOP.
    staging: ?[*]const u8 = null,
};

// The enum handles alias the same two physical instances. Callers serialize
// each instance, including across modes. Interrupt handlers do not access this.
var pending_dma_stop: [2]?DMA_Stop = @splat(null);

/// Waits for a STOP that a previous call could not finish on this instance.
pub fn wait_for_shared_dma(instance: u1) error{BusStuck}!void {
    if (pending_dma_stop[instance]) |stop| _ = try finish_dma_stop(instance, stop);
}

pub fn pending_dma_owns_staging(instance: u1, staging: [*]const u8) bool {
    const stop = pending_dma_stop[instance] orelse return false;
    return stop.staging == staging;
}

/// Returns the STOP observation time, recording the operation if release is unconfirmed.
pub fn finish_dma_stop(instance: u1, stop: DMA_Stop) error{BusStuck}!Absolute {
    errdefer pending_dma_stop[instance] = stop;
    const observed_at = try switch (stop.mode) {
        .spim => spim.num(instance).finish_dma_stop(),
        .twim => i2cdma.num(instance).finish_dma_stop(),
        .twi => i2c.num(instance).finish_stop(),
    };
    pending_dma_stop[instance] = null;
    return observed_at;
}

/// Clears the shared DMA configuration after recovery and with ENABLE disabled.
pub fn clear_shared_dma_registers(instance: u1) void {
    // nRF52840 PS v1.2 §§6.1.2, 6.25.6 and 6.31.7: SPIM and TWIM
    // share the register offsets for both DMA pointers and counts.
    const regs = spim.num(instance).get_regs();
    regs.RXD.PTR.write_raw(0);
    regs.TXD.PTR.write_raw(0);
    regs.RXD.MAXCNT.write(.{ .MAXCNT = 0 });
    regs.TXD.MAXCNT.write(.{ .MAXCNT = 0 });
}

pub fn stop_budget_us(frequency: u32, bits_per_byte: u32) u32 {
    // Allow 16 byte times and round up. Add one RTC0 tick (32,768 Hz,
    // nRF52840 Product Specification, RTC) to cover timestamp quantization.
    return @max(1_000, (16 * bits_per_byte * 1_000_000 + frequency - 1) / frequency) + 31;
}

/// Waits for release after a STOP. The cleanup deadline bounds polling for
/// missing events. Once release is observed, return its clock sample even
/// if the cleanup budget expired.
pub fn wait_for_stop(regs: anytype, deadline: anytype, now: anytype, comptime wait_for_end: bool) error{BusStuck}!Absolute {
    while (true) {
        const stopped = transfer_has_stopped(regs, wait_for_end);
        const observed_at = now();
        if (stopped) return observed_at;
        if (deadline.is_reached_by(observed_at)) break;
    }
    // The final latch can arrive between the register read and the clock sample.
    if (transfer_has_stopped(regs, wait_for_end)) return now();
    return error.BusStuck;
}

fn transfer_has_stopped(regs: anytype, comptime wait_for_end: bool) bool {
    return regs.EVENTS_STOPPED.read().EVENTS_STOPPED == .Generated and
        (!wait_for_end or regs.EVENTS_END.read().EVENTS_END == .Generated);
}

test "nRF EasyDMA STOP budget covers slow byte times and the 1 ms minimum" {
    try std.testing.expectEqual(@as(u32, 1_471), stop_budget_us(100_000, 9));
    try std.testing.expectEqual(@as(u32, 1_055), stop_budget_us(125_000, 8));
    try std.testing.expectEqual(@as(u32, 1_031), stop_budget_us(8_000_000, 8));
}

test "SPIM cleanup rechecks END after the deadline sample and timestamps that observation" {
    const fake = serial_test;
    fake.reset(.spim);
    fake.spi.EVENTS_STOPPED.raw = 1;
    fake.spi.TASKS_STOP.write(.{ .TASKS_STOP = .Trigger });
    // The fixture latches END while sampling the clock at the deadline.
    const deadline: fake.drivers.time.Deadline = .init_relative(.from_us(0), .from_us(fake.tick_us));
    const observed_at = try wait_for_stop(fake.spi, deadline, fake.get_time_since_boot, true);
    try std.testing.expectEqual(Absolute.from_us(2 * fake.tick_us), observed_at);
}

test "TWI and TWIM cleanup recheck STOPPED after the deadline sample and timestamp that observation" {
    const fake = serial_test;
    const deadline: fake.drivers.time.Deadline = .init_relative(.from_us(0), .from_us(fake.tick_us));
    inline for ([_]fake.Mode{ .twi, .twim }) |mode| {
        fake.reset(mode);
        const regs = if (mode == .twi) fake.twi else fake.twim;
        // STOPPED is the only release latch and arrives during the deadline sample.
        regs.TASKS_STOP.write(.{ .TASKS_STOP = .Trigger });
        const observed_at = try wait_for_stop(regs, deadline, fake.get_time_since_boot, false);
        try std.testing.expectEqual(Absolute.from_us(2 * fake.tick_us), observed_at);
    }
}

test "SPIM cleanup accepts STOPPED and END when the observation reaches the cleanup deadline" {
    const fake = serial_test;
    fake.reset(.spim);
    fake.bus.spim_complete_at = 300;
    // Release latches one poll before the clock sample crosses the cleanup deadline.
    fake.bus.spim_stop_delay_us = 1_000;
    const spi = spim.num(0);
    var staging: [2]u8 = undefined;
    try std.testing.expectError(error.Timeout, spi.staged_transfer_blocking([]const u8, &.{"w"}, &staging, .from_us(100)));
    try std.testing.expect(transfer_has_stopped(fake.spi, true));
    try std.testing.expectEqual(@as(u32, 0), fake.spi.TXD.MAXCNT.raw);
    try std.testing.expect(!spi.owns_staging(&staging));
}

// Host tests use the generated register layouts in RAM. The fake clock
// advances between polls. Task order is observed at the register writes.
pub const serial_test = if (serial_fixture) struct {
    const mmio = @import("serial_test_mmio");

    pub const drivers = @import("serial_drivers");
    pub const utilities = @import("serial_core").utilities;
    pub const chip = struct {
        pub const types = @import("serial_chip").types;
        pub const peripherals = struct {
            pub const SPIM0 = &serial_registers[0].spim;
            pub const SPIM1 = &serial_registers[1].spim;
            pub const TWIM0 = &serial_registers[0].twim;
            pub const TWIM1 = &serial_registers[1].twim;
            pub const TWI0 = &serial_registers[0].twi;
            pub const TWI1 = &serial_registers[1].twi;
            pub const P0 = &gpio_registers[0];
            pub const P1 = &gpio_registers[1];
        };
    };
    pub const gpio = struct {
        pub const Pin = enum {
            chip_select,
            pub fn set_direction(_: Pin, _: enum { out }) void {}
            pub fn put(_: Pin, level: u1) void {
                bus.chip_select = level;
            }
        };
    };

    const regs = chip.types.peripherals;
    const SerialRegisters = extern union {
        spim: regs.SPIM0,
        twim: regs.TWIM0,
        twi: regs.TWI0,
    };
    const Mode = enum { spim, twim, twi };
    var serial_registers: [2]SerialRegisters = undefined;
    var gpio_registers: [2]regs.P0 = undefined;
    var spi: *regs.SPIM0 = undefined;
    var twim: *regs.TWIM0 = undefined;
    var twi: *regs.TWI0 = undefined;
    const tick_us = 50;

    const Simulation = struct {
        now: u64 = 0,
        spim_chip: @TypeOf(compatibility.chip) = .nrf52840,
        spim_factory_revision: u32 = 1,
        spim_complete_at: u64 = 0,
        spim_stall_after: usize = std.math.maxInt(usize),
        spim_rx_staging: ?[]u8 = null,
        spim_stops: bool = true,
        spim_chunks: [4]struct { tx: u16, rx: u16 } = undefined,
        spim_starts: usize = 0,
        spim_stop_at: ?u64 = null,
        spim_stop_delay_us: u64 = tick_us,
        spim_pin_writes: usize = 0,
        spim_pin_writes_enabled: usize = 0,
        chip_select: u1 = 1,
        twim_completion: enum { stalled, stopped, suspend_then_stop, suspend_with_error } = .stalled,
        twim_stop_after_read: ?struct { at: u64, amount: u16 } = null,
        twim_starts: usize = 0,
        twim_stop_at: ?u64 = null,
        twim_stop_delay_us: u64 = tick_us,
        twim_release_delay_us: u64 = 0,
        twim_stops: bool = true,
        twim_suspended: bool = false,
        twi_tx_at: u64 = 300,
        twi_rx_at: u64 = 300,
        twi_tx_nack: bool = false,
        twi_rx_overrun: bool = false,
        twi_preemption: ?struct { sample_at: u64, resume_at: u64 } = null,
        twi_stop_at: ?u64 = null,
        twi_stops: bool = true,
        twi_stop_delay_us: u64 = tick_us,
        twi_suspended: bool = false,
        twi_resumed_with_shorts_cleared: bool = false,
    };

    var bus: Simulation = undefined;

    pub fn spim_chip() @TypeOf(compatibility.chip) {
        return bus.spim_chip;
    }

    pub fn spim_factory_revision() u32 {
        return bus.spim_factory_revision;
    }

    fn reset(mode: Mode) void {
        reset_instance(0, mode);
    }

    fn reset_instance(instance: u1, mode: Mode) void {
        mmio.after_read = observe_read;
        mmio.on_write = observe_write;
        pending_dma_stop = @splat(null);
        bus = .{};
        serial_registers = std.mem.zeroes(@TypeOf(serial_registers));
        gpio_registers = std.mem.zeroes(@TypeOf(gpio_registers));
        spi = &serial_registers[instance].spim;
        twim = &serial_registers[instance].twim;
        twi = &serial_registers[instance].twi;
        switch (mode) {
            .spim => spi.ENABLE.write(.{ .ENABLE = .Enabled }),
            .twim => twim.ENABLE.write(.{ .ENABLE = .Enabled }),
            .twi => twi.ENABLE.write(.{ .ENABLE = .Enabled }),
        }
    }

    fn observe_read(addr: *volatile u32) void {
        if (addr != &twim.EVENTS_STOPPED.raw) return;
        const stop = bus.twim_stop_after_read orelse return;
        if (bus.now < stop.at) return;
        bus.twim_stop_after_read = null;
        twim.RXD.AMOUNT.write(.{ .AMOUNT = stop.amount });
        twim.EVENTS_STOPPED.raw = 1;
    }

    fn observe_write(addr: *volatile u32, value: u32) void {
        if (addr == &spi.PSEL.SCK.raw or addr == &spi.PSEL.MOSI.raw or addr == &spi.PSEL.MISO.raw) {
            bus.spim_pin_writes += 1;
            if (spi.ENABLE.read().ENABLE == .Enabled) bus.spim_pin_writes_enabled += 1;
        }
        if (twim.ENABLE.read().ENABLE != .Enabled) return;
        if (addr == &twim.RXD.PTR.raw and value == 0 and twim.EVENTS_STOPPED.raw != 0) {
            // Allow the clock to advance while software clears the DMA pointers.
            bus.now += bus.twim_release_delay_us;
        }
        if (value != 1) return;
        if (addr == &twim.TASKS_RESUME.raw) {
            twim.TASKS_RESUME.raw = 0;
            bus.twim_suspended = false;
        } else if (addr == &twim.TASKS_STOP.raw) {
            twim.TASKS_STOP.raw = 0;
            if (!bus.twim_suspended) bus.twim_stop_at = bus.now;
        }
    }

    pub fn get_time_since_boot() @This().drivers.time.Absolute {
        const now = bus.now;
        bus.now += tick_us;
        std.debug.assert(bus.now <= 10_000);
        if (spi.ENABLE.read().ENABLE == .Enabled) {
            poll_spim(now);
        } else if (twim.ENABLE.read().ENABLE == .Enabled) {
            poll_twim(now);
        } else if (twi.ENABLE.read().ENABLE == .Enabled) {
            poll_twi(now);
            // The byte arrives while firmware is preempted after sampling the clock.
            if (bus.twi_preemption) |preemption| {
                if (preemption.sample_at == now) {
                    bus.now = preemption.resume_at;
                    poll_twi(bus.now);
                }
            }
        }
        return .from_us(now);
    }

    fn poll_spim(now: u64) void {
        if (spi.TASKS_START.raw != 0) {
            spi.TASKS_START.raw = 0;
            bus.spim_chunks[bus.spim_starts] = .{
                .tx = spi.TXD.MAXCNT.read().MAXCNT,
                .rx = spi.RXD.MAXCNT.read().MAXCNT,
            };
            bus.spim_starts += 1;
        }
        if (spi.TASKS_STOP.raw != 0) {
            spi.TASKS_STOP.raw = 0;
            bus.spim_stop_at = now;
        }
        if (bus.spim_stop_at) |stop_at| {
            if (bus.spim_stops and now >= stop_at + bus.spim_stop_delay_us) {
                spi.EVENTS_STOPPED.raw = 1;
                spi.EVENTS_END.raw = 1;
            }
        } else if (bus.spim_starts != 0 and bus.spim_starts <= bus.spim_stall_after and now >= bus.spim_complete_at) {
            if (bus.spim_rx_staging) |staging| {
                std.debug.assert(spi.RXD.PTR.raw == @as(u32, @truncate(@intFromPtr(staging.ptr))));
                @memset(staging[0..spi.RXD.MAXCNT.read().MAXCNT], @intCast(bus.spim_starts));
            }
            spi.EVENTS_END.raw = 1;
        }
    }

    fn poll_twim(now: u64) void {
        // Consume the driver's write-one-to-clear before injecting new errors.
        if (twim.ERRORSRC.raw == 0xFFFFFFFF) twim.ERRORSRC.raw = 0;
        if (!bus.twim_suspended and (twim.TASKS_STARTTX.raw != 0 or twim.TASKS_STARTRX.raw != 0)) {
            twim.TASKS_STARTTX.raw = 0;
            twim.TASKS_STARTRX.raw = 0;
            bus.twim_starts += 1;
            switch (bus.twim_completion) {
                .stalled => {},
                .suspend_then_stop, .suspend_with_error => {
                    twim.TXD.AMOUNT.write(.{ .AMOUNT = twim.TXD.MAXCNT.read().MAXCNT });
                    if (twim.SHORTS.read().LASTTX_SUSPEND == .Enabled) {
                        bus.twim_suspended = true;
                        twim.EVENTS_SUSPENDED.raw = 1;
                        if (bus.twim_completion == .suspend_with_error) {
                            twim.ERRORSRC.modify(.{ .DNACK = .Received });
                            twim.EVENTS_ERROR.raw = 1;
                        }
                    } else {
                        twim.EVENTS_STOPPED.raw = 1;
                    }
                },
                .stopped => {
                    twim.RXD.AMOUNT.write(.{ .AMOUNT = twim.RXD.MAXCNT.read().MAXCNT });
                    twim.EVENTS_STOPPED.raw = 1;
                },
            }
        }
        if (bus.twim_stop_at) |stop_at| {
            if (bus.twim_stops and now == stop_at + bus.twim_stop_delay_us) twim.EVENTS_STOPPED.raw = 1;
        }
    }

    fn poll_twi(now: u64) void {
        // Consume write-one-to-clear before injecting a new byte error.
        if (twi.ERRORSRC.raw == 0xFFFFFFFF) twi.ERRORSRC.raw = 0;
        if (twi.TASKS_STARTTX.raw != 0 and now >= bus.twi_tx_at) {
            twi.TASKS_STARTTX.raw = 0;
            if (bus.twi_tx_nack) {
                twi.ERRORSRC.modify(.{ .DNACK = .Present });
                twi.EVENTS_ERROR.raw = 1;
            } else {
                twi.EVENTS_TXDSENT.raw = 1;
            }
        }
        const start_rx = twi.TASKS_STARTRX.raw != 0 and now >= bus.twi_rx_at;
        const resume_rx = bus.twi_suspended and twi.TASKS_RESUME.raw != 0 and twi.TASKS_STOP.raw == 0;
        if (start_rx or resume_rx) {
            twi.TASKS_STARTRX.raw = 0;
            twi.RXD.raw = 0xA5;
            twi.EVENTS_RXDREADY.raw = 1;
            const shorts = twi.SHORTS.read();
            bus.twi_suspended = shorts.BB_SUSPEND == .Enabled;
            if (!bus.twi_suspended and shorts.BB_STOP == .Enabled) bus.twi_stop_at = now;
            if (bus.twi_rx_overrun) {
                twi.ERRORSRC.modify(.{ .OVERRUN = .Present });
                twi.EVENTS_ERROR.raw = 1;
            }
        }
        if (twi.TASKS_STOP.raw != 0) {
            twi.TASKS_STOP.raw = 0;
            bus.twi_stop_at = now;
            bus.twi_suspended = false;
            bus.twi_resumed_with_shorts_cleared = twi.TASKS_RESUME.raw != 0 and twi.SHORTS.raw == 0;
        }
        twi.TASKS_RESUME.raw = 0;
        if (bus.twi_stop_at) |stop_at| {
            if (bus.twi_stops and now == stop_at + bus.twi_stop_delay_us) twi.EVENTS_STOPPED.raw = 1;
        }
    }
} else struct {};

test "concrete and erased I2C datagrams apply deadlines and handle empty phases" {
    const fake = serial_test;
    const address: i2c.Address = @fromBackingInt(0x42);
    var adapter = drivers.I2C_DatagramDevice.init(i2c.num(0), address, .from_us(100));
    const erased = adapter.datagram_device();
    var dst: [2]u8 = undefined;

    fake.reset(.twi);
    try std.testing.expectError(error.Unsupported, erased.writev_then_readv(&.{""}, &.{ &.{}, &dst }));
    try std.testing.expectError(error.Unsupported, erased.writev_then_readv(&.{"w"}, &.{&.{}}));
    try erased.writev_then_readv(&.{""}, &.{&.{}});
    try std.testing.expectEqual(@as(u32, 0), fake.twi.TASKS_STARTTX.raw);

    try std.testing.expectError(error.Timeout, adapter.writev_then_readv(&.{"w"}, &.{dst[0..1]}));
    try std.testing.expect(fake.bus.twi_stop_at != null);
    try std.testing.expectEqual(@as(u32, 1), fake.twi.EVENTS_STOPPED.raw);

    fake.reset(.twi);
    fake.bus.twi_tx_at = 50;
    fake.bus.twi_rx_at = std.math.maxInt(u64);
    adapter.timeout = .from_us(150);
    try std.testing.expectError(error.Timeout, erased.writev_then_readv(&.{"w"}, &.{&dst}));
    try std.testing.expect(fake.twi.TASKS_STARTRX.raw != 0);
    try std.testing.expect(fake.bus.twi_resumed_with_shorts_cleared);
    try std.testing.expectEqual(@as(u32, 1), fake.twi.EVENTS_STOPPED.raw);
    try std.testing.expectEqual(.Enabled, fake.twi.ENABLE.read().ENABLE);
}

test "erased combined TWI rejects TX and RX events that arrive after the deadline" {
    const fake = serial_test;
    var adapter = drivers.I2C_DatagramDevice.init(i2c.num(0), @fromBackingInt(0x42), .from_us(200));
    for ([_]bool{ true, false }) |late_tx| {
        fake.reset(.twi);
        fake.bus.twi_tx_at = if (late_tx) 250 else 50;
        fake.bus.twi_rx_at = if (late_tx) 500 else 250;
        fake.bus.twi_preemption = .{ .sample_at = if (late_tx) 50 else 150, .resume_at = 250 };
        var dst: [1]u8 = .{0};

        try std.testing.expectError(error.Timeout, adapter.datagram_device().write_then_read("w", &dst));
        try std.testing.expectEqual(@as(u8, 0), dst[0]);
        if (late_tx) {
            try std.testing.expectEqual(@as(u32, 1), fake.twi.EVENTS_TXDSENT.raw);
            try std.testing.expectEqual(@as(u32, 0), fake.twi.TASKS_STARTRX.raw);
        } else {
            try std.testing.expectEqual(@as(u32, 1), fake.twi.EVENTS_RXDREADY.raw);
        }
        try std.testing.expectEqual(@as(u32, 1), fake.twi.EVENTS_STOPPED.raw);
    }
}

test "TWI holds the shared instance until a late STOPPED completes recovery" {
    const fake = serial_test;
    const bus = i2c.num(0);
    const addr: i2c.Address = @fromBackingInt(0x42);
    const next_addr: i2c.Address = @fromBackingInt(0x43);
    fake.reset(.twi);
    fake.bus.twi_stops = false;
    try std.testing.expectError(error.BusStuck, bus.write_blocking(addr, "w", .from_us(100)));
    try std.testing.expect(fake.bus.twi_stop_at != null);
    try std.testing.expectError(error.BusStuck, bus.write_blocking(next_addr, "x", .from_us(100)));
    try std.testing.expectError(error.BusStuck, bus.deinit());
    try std.testing.expectError(error.BusStuck, i2cdma.num(0).deinit());
    try std.testing.expectError(error.BusStuck, spim.num(0).deinit());
    try spim.num(1).deinit();
    try std.testing.expectEqual(.Enabled, fake.twi.ENABLE.read().ENABLE);
    try std.testing.expectEqual(@as(u7, 0x42), fake.twi.ADDRESS.read().ADDRESS);

    fake.twi.EVENTS_STOPPED.raw = 1;
    fake.bus.twi_stops = true;
    fake.bus.twi_tx_at = fake.bus.now + fake.tick_us;
    try bus.write_blocking(next_addr, "x", .from_us(500));
    try std.testing.expectEqual(.Enabled, fake.twi.ENABLE.read().ENABLE);
    try std.testing.expectEqual(@as(u7, 0x43), fake.twi.ADDRESS.read().ADDRESS);
}

test "TWI write, read and combined transfers wait for STOPPED before success" {
    const fake = serial_test;
    const bus = i2c.num(0);
    const addr: i2c.Address = @fromBackingInt(0x42);
    const next_addr: i2c.Address = @fromBackingInt(0x43);
    const Operation = enum { write, read, combined };
    const Stop = enum { before_deadline, at_deadline, at_cleanup_limit, missing };

    for (std.enums.values(Operation)) |operation| {
        for (std.enums.values(Stop)) |stop| {
            fake.reset(.twi);
            fake.bus.twi_tx_at = 50;
            fake.bus.twi_rx_at = 150;
            fake.bus.twi_stop_delay_us = if (stop == .at_cleanup_limit)
                // Reads take two more polls between arming STOP and starting cleanup.
                1_450 + @as(u64, if (operation == .write) 0 else 2 * fake.tick_us)
            else
                400;
            fake.bus.twi_stops = stop != .missing;
            // The first STOPPED observation samples at 600 us for write and
            // 700 us for read or combined. A second clock read advances a tick.
            const stop_sample_us: u64 = if (operation == .write) 600 else 700;
            const timeout = fake.drivers.time.Duration.from_us(switch (stop) {
                .before_deadline => stop_sample_us + fake.tick_us,
                .at_deadline => stop_sample_us,
                .at_cleanup_limit, .missing => 1_000,
            });
            var dst: [2]u8 = .{ 0, 0 };
            const result = switch (operation) {
                .write => bus.write_blocking(addr, "w", timeout),
                .read => bus.read_blocking(addr, &dst, timeout),
                .combined => bus.writev_then_readv_blocking(addr, &.{"w"}, &.{&dst}, timeout),
            };
            switch (stop) {
                .before_deadline => try result,
                .at_deadline, .at_cleanup_limit => try std.testing.expectError(error.Timeout, result),
                .missing => try std.testing.expectError(error.BusStuck, result),
            }
            if (operation != .write) try std.testing.expectEqualSlices(u8, &.{ 0xA5, 0xA5 }, &dst);
            try std.testing.expect(fake.bus.twi_stop_at != null);
            try std.testing.expectEqual(@as(u32, @intFromBool(stop != .missing)), fake.twi.EVENTS_STOPPED.raw);
            if (stop == .missing) {
                try std.testing.expectError(error.BusStuck, bus.write_blocking(next_addr, "x", timeout));
                try std.testing.expectError(error.BusStuck, spim.num(0).deinit());
                try std.testing.expectEqual(@as(u7, 0x42), fake.twi.ADDRESS.read().ADDRESS);
                try std.testing.expectEqual(.Enabled, fake.twi.ENABLE.read().ENABLE);
                fake.twi.EVENTS_STOPPED.raw = 1;
            } else {
                try std.testing.expectEqual(null, pending_dma_stop[0]);
            }
            try bus.deinit();
        }
    }
}

test "TWI byte errors stop the combined transfer before release or retry" {
    const fake = serial_test;
    const bus = i2c.num(0);
    const addr: i2c.Address = @fromBackingInt(0x42);
    const next_addr: i2c.Address = @fromBackingInt(0x43);

    for ([_]bool{ false, true }) |fail_rx| {
        for ([_]bool{ false, true }) |stops| {
            fake.reset(.twi);
            fake.bus.twi_tx_at = 50;
            fake.bus.twi_rx_at = 150;
            fake.bus.twi_tx_nack = !fail_rx;
            fake.bus.twi_rx_overrun = fail_rx;
            fake.bus.twi_stops = stops;
            var dst: [2]u8 = .{ 0, 0 };

            const expected: i2c.Error = if (!stops) error.BusStuck else if (fail_rx) error.Overrun else error.NoAcknowledge;
            try std.testing.expectError(expected, bus.writev_then_readv_blocking(addr, &.{"w"}, &.{&dst}, .from_us(300)));
            try std.testing.expectEqualSlices(u8, &.{ 0, 0 }, &dst);
            try std.testing.expect(fake.bus.twi_stop_at != null);
            try std.testing.expect(fake.bus.twi_resumed_with_shorts_cleared);
            try std.testing.expectEqual(@as(u32, @intFromBool(stops)), fake.twi.EVENTS_STOPPED.raw);

            if (!stops) {
                try std.testing.expectError(error.BusStuck, bus.write_blocking(next_addr, "x", .from_us(200)));
                try std.testing.expectEqual(@as(u7, 0x42), fake.twi.ADDRESS.read().ADDRESS);
                try std.testing.expectEqual(.Enabled, fake.twi.ENABLE.read().ENABLE);
                fake.twi.EVENTS_STOPPED.raw = 1;
            }
            try bus.deinit();
        }
    }
}

test "concrete addressed I2C adapter uses the vectored non-DMA transaction" {
    const fake = serial_test;
    fake.reset(.twi);
    fake.bus.twi_tx_at = 50;
    fake.bus.twi_rx_at = 100;
    fake.bus.twi_stop_delay_us = 3 * fake.tick_us;
    const adapter = drivers.I2C_Device.init(i2c.num(0), .from_us(500));
    var dst: [1]u8 = .{0};
    try adapter.write_then_read(@fromBackingInt(0x42), "w", &dst);
    try std.testing.expectEqual(@as(u7, 0x42), fake.twi.ADDRESS.read().ADDRESS);
    try std.testing.expectEqual(@as(u8, 0xA5), dst[0]);
    try std.testing.expectEqual(@as(u32, 1), fake.twi.EVENTS_STOPPED.raw);

    fake.reset(.twi);
    fake.bus.twi_tx_at = 50;
    fake.bus.twi_rx_at = 100;
    fake.bus.twi_rx_overrun = true;
    fake.bus.twi_stops = false;
    dst[0] = 0;
    try std.testing.expectError(error.UnknownAbort, adapter.write_then_read(@fromBackingInt(0x42), "w", &dst));
    try std.testing.expect(fake.bus.twi_stop_at != null);
    try std.testing.expectEqual(@as(u8, 0), dst[0]);
    try std.testing.expectError(error.UnknownAbort, adapter.write_then_read(@fromBackingInt(0x43), "w", &dst));
    try std.testing.expectEqual(@as(u7, 0x42), fake.twi.ADDRESS.read().ADDRESS);
    fake.twi.EVENTS_STOPPED.raw = 1;
    try i2c.num(0).deinit();
}

test "concrete SPI adapter keeps its timeout across scalar, vectored and erased calls" {
    const fake = serial_test;
    var adapter = drivers.SPI_Device.init(spim.num(0), null);
    adapter.timeout = .from_us(100);
    var rx: [1]u8 = undefined;
    const Method = enum { write, writev, read, readv, erased_write, erased_read };
    inline for (std.enums.values(Method)) |method| {
        fake.reset(.spim);
        fake.bus.spim_complete_at = 300;
        const result = switch (method) {
            .write => adapter.write("w"),
            .writev => adapter.writev(&.{"w"}),
            .read => adapter.read(&rx),
            .readv => adapter.readv(&.{&rx}),
            .erased_write => adapter.datagram_device().write("w"),
            .erased_read => adapter.datagram_device().read(&rx),
        };
        try std.testing.expectError(error.Timeout, result);
        try std.testing.expectEqual(@as(usize, 1), fake.bus.spim_starts);
        try std.testing.expect(fake.bus.spim_stop_at != null);
        try std.testing.expectEqual(@as(u32, 1), fake.spi.EVENTS_STOPPED.raw);
        try std.testing.expectEqual(@as(u32, 1), fake.spi.EVENTS_END.raw);
        try std.testing.expectEqual(.Enabled, fake.spi.ENABLE.read().ENABLE);
    }
}

test "SPIM balances concrete DMA tails for reads, writes and asymmetric transfers" {
    const fake = serial_test;
    const spi = spim.num(0);
    var rx: [65_536]u8 = undefined;
    var tx: [65_537]u8 = undefined;

    const Method = enum { read, readv, tx_exhausted, tx_continues, write };
    inline for (std.enums.values(Method)) |method| {
        fake.reset(.spim);
        switch (method) {
            .read => try spi.read_blocking(&rx, null),
            .readv => try spi.readv_blocking(&.{&rx}, null),
            .tx_exhausted => try spi.transceive_blocking("w", &rx, null),
            .tx_continues => try spi.transceive_blocking(&tx, &rx, null),
            .write => try spi.write_blocking(tx[0..rx.len], null),
        }
        try std.testing.expectEqual(@as(usize, 2), fake.bus.spim_starts);
        const first = fake.bus.spim_chunks[0];
        const last = fake.bus.spim_chunks[1];
        try std.testing.expectEqual(@as(u16, switch (method) {
            .read, .readv => 0,
            .tx_exhausted => 1,
            .tx_continues, .write => 65_534,
        }), first.tx);
        try std.testing.expectEqual(@as(u16, switch (method) {
            .tx_continues => 3,
            .write => 2,
            else => 0,
        }), last.tx);
        try std.testing.expectEqual(@as(u16, if (method == .write) 0 else 65_534), first.rx);
        try std.testing.expectEqual(@as(u16, if (method == .write) 0 else 2), last.rx);
    }
}

test "SPIM decides transfer timeout using the END observation sample" {
    const fake = serial_test;
    fake.reset(.spim);
    fake.bus.spim_complete_at = 100;
    try std.testing.expectError(error.Timeout, spim.num(0).write_blocking("w", .from_us(125)));
    try std.testing.expectEqual(null, fake.bus.spim_stop_at);
    try std.testing.expectEqual(@as(u32, 0), fake.spi.TXD.MAXCNT.raw);

    fake.reset(.spim);
    fake.bus.spim_complete_at = 100;
    try spim.num(0).write_blocking("w", .from_us(200));
    try std.testing.expectEqual(@as(u64, 200), fake.bus.now);
    try std.testing.expectEqual(@as(u32, 0), fake.spi.TXD.MAXCNT.raw);
}

test "SPIM keeps the instance and DMA buffers outstanding until STOPPED and END" {
    const fake = serial_test;
    const spi = spim.num(0);
    var adapter = drivers.SPI_Device.init(spi, null);
    adapter.timeout = .from_us(100);
    fake.reset(.spim);
    fake.bus.spim_complete_at = 300;
    fake.bus.spim_stops = false;
    try std.testing.expectError(error.BusStuck, spi.write_blocking("w", .from_us(100)));
    const stop_at = fake.bus.spim_stop_at;
    try std.testing.expect(stop_at != null);
    try std.testing.expectEqual(.Enabled, fake.spi.ENABLE.read().ENABLE);
    const tx_ptr = fake.spi.TXD.PTR.raw;

    fake.spi.EVENTS_END.raw = 1;
    try std.testing.expectError(error.IoError, adapter.datagram_device().write("new"));
    try std.testing.expectEqual(@as(usize, 1), fake.bus.spim_starts);
    try std.testing.expectEqual(tx_ptr, fake.spi.TXD.PTR.raw);
    try std.testing.expectEqual(stop_at, fake.bus.spim_stop_at);

    fake.spi.EVENTS_END.raw = 0;
    fake.spi.EVENTS_STOPPED.raw = 1;
    try std.testing.expectError(error.BusStuck, spi.deinit());
    try std.testing.expectEqual(.Enabled, fake.spi.ENABLE.read().ENABLE);
    fake.spi.EVENTS_END.raw = 1;
    try spi.deinit();
    try std.testing.expectEqual(.Disabled, fake.spi.ENABLE.read().ENABLE);
}

test "SPI connect guards chip select until the shared SPIM STOP releases DMA" {
    const fake = serial_test;
    const spi = spim.num(0);
    for ([_]bool{ false, true }) |erased| {
        fake.reset(.spim);
        var adapter = drivers.SPI_Device.init(spi, .{ .pin = .chip_select });
        fake.bus.spim_complete_at = 300;
        fake.bus.spim_stops = false;
        try std.testing.expectError(error.BusStuck, spi.write_blocking("w", .from_us(100)));

        const blocked = if (erased) adapter.datagram_device().connect() else adapter.connect();
        try std.testing.expectError(error.IoError, blocked);
        try std.testing.expectEqual(@as(u1, 1), fake.bus.chip_select);

        fake.spi.EVENTS_STOPPED.raw = 1;
        fake.spi.EVENTS_END.raw = 1;
        if (erased) try adapter.datagram_device().connect() else try adapter.connect();
        try std.testing.expectEqual(@as(u32, 0), fake.spi.TXD.MAXCNT.raw);
        try std.testing.expectEqual(@as(u1, 0), fake.bus.chip_select);
    }
}

test "erased SPIM retains staged writes through BusStuck and recovers before reusing staging" {
    const fake = serial_test;
    var adapter = drivers.SPI_Device.init(spim.num(0), null);
    adapter.timeout = .from_us(300);
    const device = adapter.datagram_device();
    fake.reset(.spim);
    fake.bus.spim_stall_after = 1;
    fake.bus.spim_stops = false;
    const staging = &adapter._dma.bytes;
    var caller: [staging.len + 1]u8 = @splat(0x34);
    caller[caller.len - 1] = 0x56;
    try std.testing.expectError(error.IoError, device.write(&caller));
    const staging_ptr: u32 = @truncate(@intFromPtr(staging));
    try std.testing.expectEqual(staging_ptr, fake.spi.TXD.PTR.raw);
    try std.testing.expectEqual(staging_ptr, fake.spi.RXD.PTR.raw);
    try std.testing.expectEqual(@as(usize, 2), fake.bus.spim_starts);
    try std.testing.expectEqual(@as(u16, staging.len), fake.bus.spim_chunks[0].tx);
    try std.testing.expectEqual(@as(u16, 1), fake.bus.spim_chunks[1].tx);
    @memset(&caller, 0);
    try std.testing.expectError(error.IoError, device.write("new"));
    try std.testing.expectEqual(@as(u8, 0x56), staging[0]);
    try std.testing.expectEqual(@as(usize, 2), fake.bus.spim_starts);

    fake.spi.EVENTS_STOPPED.raw = 1;
    fake.spi.EVENTS_END.raw = 1;
    fake.bus.spim_stop_at = null;
    fake.bus.spim_stall_after = 3;
    try device.write("new");
    try std.testing.expectEqualSlices(u8, "new", staging[0..3]);
}

test "erased SPIM copies only completed read chunks under one deadline" {
    const fake = serial_test;
    var adapter = drivers.SPI_Device.init(spim.num(0), null);
    adapter.timeout = .from_us(450);
    const device = adapter.datagram_device();
    fake.reset(.spim);
    const staging = &adapter._dma.bytes;
    fake.bus.spim_rx_staging = staging;
    fake.bus.spim_stall_after = 2;
    fake.bus.spim_stops = false;
    var first: [staging.len + 1]u8 = @splat(0);
    var last: [1]u8 = @splat(0);
    try std.testing.expectError(error.IoError, device.readv(&.{ &first, &last }));
    const staging_ptr: u32 = @truncate(@intFromPtr(staging));
    try std.testing.expectEqual(staging_ptr, fake.spi.RXD.PTR.raw);
    try std.testing.expectEqual(staging_ptr, fake.spi.TXD.PTR.raw);
    try std.testing.expectEqual(@as(usize, 3), fake.bus.spim_starts);
    try std.testing.expectEqual(@as(?u64, 500), fake.bus.spim_stop_at);
    try std.testing.expectEqual(@as(u16, staging.len - 1), fake.bus.spim_chunks[0].rx);
    try std.testing.expectEqual(@as(u16, 2), fake.bus.spim_chunks[1].rx);
    try std.testing.expectEqual(@as(u16, 1), fake.bus.spim_chunks[2].rx);
    for (first[0 .. first.len - 2]) |byte| try std.testing.expectEqual(@as(u8, 1), byte);
    try std.testing.expectEqualSlices(u8, &.{ 2, 2 }, first[first.len - 2 ..]);
    try std.testing.expectEqual(@as(u8, 0), last[0]);
}

test "erased SPIM rebind keeps staging reserved for the original bus" {
    const fake = serial_test;
    const original = spim.num(0);
    const next = spim.num(1);
    var adapter = drivers.SPI_Device.init(original, .{ .pin = .chip_select });
    adapter.timeout = .from_us(100);
    const device = adapter.datagram_device();
    fake.reset(.spim);
    fake.bus.spim_stall_after = 0;
    fake.bus.spim_stops = false;
    try std.testing.expectError(error.IoError, device.write("old"));

    adapter.bus = next;
    const next_regs = next.get_regs();
    next_regs.ENABLE.write(.{ .ENABLE = .Enabled });
    try std.testing.expectError(error.IoError, adapter.connect());
    try std.testing.expectError(error.IoError, device.connect());
    try std.testing.expectEqual(@as(u1, 1), fake.bus.chip_select);
    var rx: [1]u8 = @splat(0xA5);
    try std.testing.expectError(error.IoError, device.write("new"));
    try std.testing.expectError(error.IoError, device.read(&rx));
    try std.testing.expectEqual(@as(u8, 0xA5), rx[0]);
    try std.testing.expectEqualSlices(u8, "old", adapter._dma.bytes[0..3]);
    try std.testing.expectEqual(@as(u32, 0), next_regs.TASKS_START.raw);
    try std.testing.expectEqual(@as(u32, 3), original.get_regs().TXD.MAXCNT.raw);

    original.get_regs().EVENTS_STOPPED.raw = 1;
    original.get_regs().EVENTS_END.raw = 1;
    try device.connect();
    try std.testing.expectEqual(@as(u1, 0), fake.bus.chip_select);
    device.disconnect();
    try adapter.connect();
    try std.testing.expectEqual(@as(u1, 0), fake.bus.chip_select);
    adapter.disconnect();
    fake.spi = fake.chip.peripherals.SPIM1;
    fake.bus.spim_stop_at = null;
    fake.bus.spim_stall_after = 2;
    adapter.timeout = .from_us(200);
    try device.write("new");
    try std.testing.expectEqual(@as(u32, 0), original.get_regs().TXD.MAXCNT.raw);
    try std.testing.expectEqual(@as(usize, 2), fake.bus.spim_starts);
    try std.testing.expectEqualSlices(u8, "new", adapter._dma.bytes[0..3]);
}

test "erased SPIM staging is reusable on rebind despite a foreign STOP" {
    const fake = serial_test;
    const original = spim.num(0);
    const next = spim.num(1);
    for ([_]bool{ false, true }) |previously_owned| {
        var adapter = drivers.SPI_Device.init(original, null);
        adapter.timeout = .from_us(100);
        const device = adapter.datagram_device();
        fake.reset(.spim);
        fake.bus.spim_stall_after = 0;
        fake.bus.spim_stops = false;

        if (previously_owned) {
            try std.testing.expectError(error.IoError, device.write("old"));
            fake.spi.EVENTS_STOPPED.raw = 1;
            fake.spi.EVENTS_END.raw = 1;
            try original.wait_for_dma();
            fake.bus.spim_stop_at = null;
        }

        var foreign = drivers.SPI_Device.init(original, null);
        foreign.timeout = .from_us(100);
        try std.testing.expectError(error.IoError, foreign.datagram_device().write("foreign"));
        if (!previously_owned) {
            // Neither entry guard lends this adapter's staging to the STOP.
            var rx: [1]u8 = @splat(0xA5);
            try std.testing.expectError(error.IoError, device.read(&rx));
            try std.testing.expectError(error.IoError, device.write("blocked"));
            try std.testing.expectEqual(@as(u8, 0xA5), rx[0]);
        }

        adapter.bus = next;
        fake.spi = fake.chip.peripherals.SPIM1;
        fake.spi.ENABLE.write(.{ .ENABLE = .Enabled });
        fake.bus.spim_stop_at = null;
        const starts = fake.bus.spim_starts;
        fake.bus.spim_stall_after = starts + 1;
        adapter.timeout = .from_us(200);
        try device.write("new");
        try std.testing.expectEqual(starts + 1, fake.bus.spim_starts);
        try std.testing.expectEqual(@as(u32, "foreign".len), original.get_regs().TXD.MAXCNT.raw);
        try std.testing.expectEqualSlices(u8, "foreign", foreign._dma.bytes[0.."foreign".len]);

        original.get_regs().EVENTS_STOPPED.raw = 1;
        original.get_regs().EVENTS_END.raw = 1;
        try original.wait_for_dma();
    }
}

test "erased SPIM rejects overlapping write and read chunks before starting DMA" {
    const fake = serial_test;
    const spi = spim.num(0);
    var adapter = drivers.SPI_Device.init(spi, null);
    const device = adapter.datagram_device();
    fake.reset(.spim);
    const staging = &adapter._dma.bytes;
    @memset(staging, 0x5A);
    var rx: [1]u8 = @splat(0xA5);
    try std.testing.expectError(error.Unsupported, device.writev(&.{ "ok", staging[1..3] }));
    try std.testing.expectError(error.Unsupported, device.readv(&.{ &rx, staging[2..4] }));
    try std.testing.expectEqual(@as(u8, 0xA5), rx[0]);
    for (staging) |byte| try std.testing.expectEqual(@as(u8, 0x5A), byte);

    var writes = [1][]const u8{"w"};
    try std.testing.expectError(error.InvalidStaging, spi.staged_transfer_blocking(
        []const u8,
        &writes,
        std.mem.asBytes(&writes),
        null,
    ));
    try std.testing.expectEqual(@as(usize, 0), fake.bus.spim_starts);
    try std.testing.expectEqual(@as(u32, 0), fake.spi.TASKS_START.raw);
}

test "SPIM rejects empty staging for reads and writes with an indefinite timeout" {
    const fake = serial_test;
    const spi = spim.num(0);
    fake.reset(.spim);
    var rx: [1]u8 = @splat(0xA5);
    try std.testing.expectError(error.InvalidStaging, spi.staged_transfer_blocking([]const u8, &.{"w"}, &.{}, null));
    try std.testing.expectError(error.InvalidStaging, spi.staged_transfer_blocking([]u8, &.{&rx}, &.{}, null));
    try std.testing.expectEqual(@as(u8, 0xA5), rx[0]);
    try std.testing.expectEqual(@as(u64, 0), fake.bus.now);
    try std.testing.expectEqual(@as(u32, 0), fake.spi.TASKS_START.raw);
}

test "SPIM staged retries finish pending recovery before rejecting invalid staging" {
    const fake = serial_test;
    const spi = spim.num(0);
    fake.reset(.spim);
    fake.bus.spim_complete_at = 300;
    fake.bus.spim_stops = false;
    var previous: [3]u8 = @splat(0x5A);
    try std.testing.expectError(error.BusStuck, spi.write_blocking(&previous, .from_us(100)));

    try std.testing.expectError(error.BusStuck, spi.staged_transfer_blocking([]const u8, &.{"w"}, &.{}, null));
    try std.testing.expectError(error.BusStuck, spi.staged_transfer_blocking([]u8, &.{&previous}, &previous, null));
    try std.testing.expectEqual(@as(u32, previous.len), fake.spi.TXD.MAXCNT.raw);
    try std.testing.expectEqual(@as(usize, 1), fake.bus.spim_starts);

    fake.spi.EVENTS_STOPPED.raw = 1;
    fake.spi.EVENTS_END.raw = 1;
    try std.testing.expectError(error.InvalidStaging, spi.staged_transfer_blocking([]u8, &.{&previous}, &previous, null));
    try std.testing.expectError(error.InvalidStaging, spi.staged_transfer_blocking([]const u8, &.{"w"}, &.{}, null));
    try std.testing.expectEqual(@as(u32, 0), fake.spi.TXD.MAXCNT.raw);
    try std.testing.expectEqual(@as(usize, 1), fake.bus.spim_starts);
}

test "SPIM rejects anomaly 58 reads on affected silicon before starting any DMA" {
    const fake = serial_test;
    const spi = spim.num(0);
    var adapter: drivers.SPI_Device = .{ .bus = spi };
    const erased = adapter.datagram_device();
    var rx: [3]u8 = @splat(0xAA);

    for ([_]@TypeOf(compatibility.chip){ .nrf52, .nrf52840 }) |chip| {
        fake.reset(.spim);
        fake.bus.spim_chip = chip;
        fake.bus.spim_factory_revision = 0; // nRF52840 Engineering A
        fake.bus.spim_rx_staging = &adapter._dma.bytes;
        try std.testing.expectError(error.Unsupported, erased.read(rx[0..1]));
        try std.testing.expectError(error.Unsupported, erased.readv(&.{ rx[0..2], rx[2..] }));
        try std.testing.expectError(error.Unsupported, spi.read_blocking(rx[0..1], null));
        try std.testing.expectError(error.Unsupported, spi.readv_blocking(&.{ rx[0..2], rx[2..] }, null));
        try std.testing.expectError(error.Unsupported, spi.transceive_blocking("x", rx[0..1], null));
        try std.testing.expectEqual(@as(usize, 0), fake.bus.spim_starts);
        try std.testing.expectEqual(@as(u32, 0), fake.spi.TASKS_START.raw);
        try std.testing.expectEqualSlices(u8, &.{ 0xAA, 0xAA, 0xAA }, &rx);
    }

    fake.reset(.spim);
    fake.bus.spim_rx_staging = &adapter._dma.bytes;
    try std.testing.expectEqual(@as(usize, 1), try erased.read(rx[0..1]));
    try std.testing.expectEqual(@as(usize, 1), fake.bus.spim_starts);
    try std.testing.expectEqual(@as(u8, 1), rx[0]);
}

test "SPIM staged reads reject splits that require an extra single-byte chunk" {
    const fake = serial_test;
    const spi = spim.num(0);
    fake.reset(.spim);
    var rx: [4]u8 = @splat(0);
    var staging: [2]u8 = undefined;
    try std.testing.expectError(error.InvalidStaging, spi.staged_transfer_blocking([]u8, &.{rx[0..2]}, staging[0..1], null));
    try std.testing.expectError(error.InvalidStaging, spi.staged_transfer_blocking([]u8, &.{rx[0..3]}, &staging, null));
    try std.testing.expectEqual(@as(usize, 0), fake.bus.spim_starts);

    fake.bus.spim_rx_staging = &staging;
    try spi.staged_transfer_blocking([]u8, &.{&rx}, &staging, null);
    try std.testing.expectEqual(@as(usize, 2), fake.bus.spim_starts);
    try std.testing.expectEqualSlices(u8, &.{ 1, 1, 2, 2 }, &rx);
}

test "SPIM apply waits for recovery and writes PSEL with SPIM disabled" {
    const fake = serial_test;
    const sck = gpio.num(0, 5);
    var dst: [1]u8 = undefined;
    for ([_]u1{ 0, 1 }) |instance| {
        const spi = spim.num(instance);
        for ([_]fake.Mode{ .spim, .twim }) |mode| {
            fake.reset_instance(instance, mode);
            if (mode == .spim) {
                fake.bus.spim_complete_at = 300;
                fake.bus.spim_stops = false;
                try std.testing.expectError(error.BusStuck, spi.write_blocking("w", .from_us(100)));
                fake.spi.EVENTS_STOPPED.raw = 1;
            } else {
                fake.bus.twim_stops = false;
                try std.testing.expectError(error.BusStuck, i2cdma.num(instance).read_blocking(@fromBackingInt(0x42), &dst, .from_us(100)));
            }

            const enable = fake.spi.ENABLE.raw;
            const before_wait = fake.bus.now;
            const other = spim.num(instance ^ 1);
            try other.apply(.{ .sck_pin = sck });
            try other.deinit();
            try std.testing.expectEqual(before_wait, fake.bus.now);

            try std.testing.expectError(error.BusStuck, spi.apply(.{ .sck_pin = sck }));
            try std.testing.expect(fake.bus.now > before_wait);
            try std.testing.expectError(error.BusStuck, spi.deinit());
            try std.testing.expectEqual(enable, fake.spi.ENABLE.raw);
            try std.testing.expectEqual(@as(usize, 0), fake.bus.spim_pin_writes);

            if (mode == .spim) {
                fake.spi.EVENTS_END.raw = 1;
            } else {
                fake.twim.EVENTS_STOPPED.raw = 1;
            }
            try spi.apply(.{ .sck_pin = sck, .miso_pin = gpio.num(0, 6), .mosi_pin = gpio.num(0, 7) });
            try std.testing.expectEqual(@as(usize, 3), fake.bus.spim_pin_writes);
            try std.testing.expectEqual(@as(usize, 0), fake.bus.spim_pin_writes_enabled);
            try std.testing.expectEqual(sck.index(), fake.spi.PSEL.SCK.read().PIN);
            try std.testing.expectEqual(.Enabled, fake.spi.ENABLE.read().ENABLE);
            const after_apply = fake.bus.now;
            try expect_shared_dma_cleared();
            try spi.deinit();
            try std.testing.expectEqual(after_apply, fake.bus.now);
        }
    }
}

test "TWIM waits for STOPPED after a transfer timeout" {
    const fake = serial_test;
    const bus = i2cdma.num(0);
    const addr: i2cdma.Address = @fromBackingInt(0x42);
    fake.reset(.twim);
    var dst: [1]u8 = undefined;
    try std.testing.expectError(error.Timeout, bus.read_blocking(addr, &dst, .from_us(100)));
    try std.testing.expect(fake.bus.twim_stop_at != null);
    try std.testing.expectEqual(@as(u32, 1), fake.twim.EVENTS_STOPPED.raw);
    try std.testing.expectEqual(.Enabled, fake.twim.ENABLE.read().ENABLE);
}

test "TWIM reports timeout when STOPPED first appears during deadline cleanup" {
    const fake = serial_test;
    const bus = i2cdma.num(0);
    const addr: i2cdma.Address = @fromBackingInt(0x42);
    var dst: [2]u8 = undefined;

    fake.reset(.twim);
    fake.bus.twim_stop_after_read = .{ .at = 100, .amount = dst.len };
    try std.testing.expectError(error.Timeout, bus.read_blocking(addr, &dst, .from_us(100)));
    try std.testing.expectEqual(null, fake.bus.twim_stop_at);
    try std.testing.expectEqual(@as(u32, 0), fake.twim.RXD.PTR.raw);
}

test "TWIM blocks retries and deinit until a late STOPPED releases DMA" {
    const fake = serial_test;
    const bus = i2cdma.num(0);
    const addr: i2cdma.Address = @fromBackingInt(0x42);
    var dst: [1]u8 = undefined;
    var next: [2]u8 = undefined;
    fake.reset(.twim);
    fake.bus.twim_stops = false;
    try std.testing.expectError(error.BusStuck, bus.read_blocking(addr, &dst, .from_us(100)));
    const stop_at = fake.bus.twim_stop_at;
    try std.testing.expect(stop_at != null);
    try std.testing.expectEqual(.Enabled, fake.twim.ENABLE.read().ENABLE);
    const rx_ptr = fake.twim.RXD.PTR.raw;
    try std.testing.expectError(error.BusStuck, bus.read_blocking(addr, &next, .from_us(100)));
    try std.testing.expectError(error.BusStuck, bus.deinit());
    try std.testing.expectEqual(.Enabled, fake.twim.ENABLE.read().ENABLE);
    try std.testing.expectEqual(@as(usize, 1), fake.bus.twim_starts);
    try std.testing.expectEqual(rx_ptr, fake.twim.RXD.PTR.raw);
    try std.testing.expectEqual(stop_at, fake.bus.twim_stop_at);

    fake.twim.EVENTS_STOPPED.raw = 1;
    fake.bus.twim_completion = .stopped;
    try bus.read_blocking(addr, &next, .from_us(150));
    try std.testing.expectEqual(@as(usize, 2), fake.bus.twim_starts);
    try bus.deinit();
    try std.testing.expectEqual(.Disabled, fake.twim.ENABLE.read().ENABLE);
}

test "TWIM resumes a suspended transfer before stopping on a bus error" {
    const fake = serial_test;
    const bus = i2cdma.num(0);
    const addr: i2cdma.Address = @fromBackingInt(0x42);
    // With the longer delay, STOPPED is already set when the cleanup clock
    // sample crosses the budget.
    for ([_]u64{ fake.tick_us, 1_450 }) |stop_delay_us| {
        fake.reset(.twim);
        fake.bus.twim_completion = .suspend_with_error;
        fake.bus.twim_stop_delay_us = stop_delay_us;
        try std.testing.expectError(error.NoAcknowledge, bus.writev_blocking(addr, &.{ "w", "x" }, .from_us(150)));
        try std.testing.expectEqual(@as(usize, 1), fake.bus.twim_starts);
        try std.testing.expectEqual(@as(u32, 1), fake.twim.EVENTS_STOPPED.raw);
        try std.testing.expectEqual(@as(u32, 0), fake.twim.TXD.PTR.raw);
        try std.testing.expectEqual(null, pending_dma_stop[0]);
        try std.testing.expectEqual(.Enabled, fake.twim.ENABLE.read().ENABLE);
    }
}

test "TWIM samples STOPPED before releasing DMA" {
    const fake = serial_test;
    const bus = i2cdma.num(0);
    const addr: i2cdma.Address = @fromBackingInt(0x42);
    var dst: [1]u8 = undefined;
    fake.reset(.twim);
    fake.bus.twim_completion = .stopped;
    fake.bus.twim_release_delay_us = 100;
    try bus.read_blocking(addr, &dst, .from_us(150));
    try std.testing.expectEqual(@as(u32, 0), fake.twim.RXD.PTR.raw);
    try std.testing.expectEqual(null, fake.bus.twim_stop_at);
}

test "TWIM accepts timely STOPPED and does not resume at or after the deadline" {
    const fake = serial_test;
    const bus = i2cdma.num(0);
    const addr: i2cdma.Address = @fromBackingInt(0x42);
    var dst: [1]u8 = undefined;
    fake.reset(.twim);
    fake.bus.twim_completion = .stopped;
    try bus.read_blocking(addr, &dst, .from_us(150));
    try std.testing.expectEqual(null, fake.bus.twim_stop_at);

    for ([_]u64{ 50, 100, 150 }) |timeout| {
        fake.reset(.twim);
        fake.bus.twim_completion = .suspend_then_stop;
        try std.testing.expectError(error.Timeout, bus.writev_blocking(addr, &.{ "w", "x" }, .from_us(timeout)));
        try std.testing.expectEqual(@as(usize, 1), fake.bus.twim_starts);
        try std.testing.expect(fake.bus.twim_stop_at != null);
        try std.testing.expectEqual(@as(u32, 1), fake.twim.EVENTS_STOPPED.raw);
    }

    fake.reset(.twim);
    fake.bus.twim_completion = .suspend_then_stop;
    try bus.writev_blocking(addr, &.{ "w", "x" }, .from_us(300));
    try std.testing.expectEqual(@as(usize, 2), fake.bus.twim_starts);
    try std.testing.expectEqual(null, fake.bus.twim_stop_at);
}

test "TWI apply preserves shared instances with pending EasyDMA recovery" {
    try check_twi_mode_switch(.apply);
}

test "TWIM apply preserves shared instances with pending SPIM recovery" {
    const fake = serial_test;
    const scl_pin = gpio.num(0, 8);
    const sda_pin = gpio.num(0, 9);
    for ([_]u1{ 0, 1 }) |instance| {
        const twim = i2cdma.num(instance);
        const twi = i2c.num(instance);
        fake.reset_instance(instance, .spim);
        fake.bus.spim_complete_at = 300;
        fake.bus.spim_stops = false;
        try std.testing.expectError(error.BusStuck, spim.num(instance).write_blocking("w", .from_us(100)));
        fake.spi.EVENTS_STOPPED.raw = 1;
        const scl = fake.twim.PSEL.SCL.raw;
        const sda = fake.twim.PSEL.SDA.raw;
        const tx_count = fake.spi.TXD.MAXCNT.raw;
        const before_wait = fake.bus.now;
        try std.testing.expectError(error.BusStuck, twim.apply(.{ .scl_pin = scl_pin, .sda_pin = sda_pin }));
        try std.testing.expect(fake.bus.now > before_wait);
        try std.testing.expectError(error.BusStuck, twi.apply(.{ .scl_pin = scl_pin, .sda_pin = sda_pin }));
        try std.testing.expectError(error.BusStuck, twim.deinit());
        try std.testing.expectError(error.BusStuck, twi.deinit());
        const address: i2c.Address = @fromBackingInt(0x42);
        try std.testing.expectError(error.BusStuck, twim.write_blocking(address, "w", .from_us(100)));
        try std.testing.expectError(error.BusStuck, twi.write_blocking(address, "w", .from_us(100)));
        try std.testing.expectEqual(.Enabled, fake.spi.ENABLE.read().ENABLE);
        try std.testing.expectEqual(scl, fake.twim.PSEL.SCL.raw);
        try std.testing.expectEqual(sda, fake.twim.PSEL.SDA.raw);
        try std.testing.expectEqual(tx_count, fake.spi.TXD.MAXCNT.raw);

        fake.spi.EVENTS_END.raw = 1;
        try twim.apply(.{ .scl_pin = scl_pin, .sda_pin = sda_pin });
        try std.testing.expectEqual(.Enabled, fake.twim.ENABLE.read().ENABLE);
        try std.testing.expectEqual(scl_pin.index(), fake.twim.PSEL.SCL.read().PIN);
        try std.testing.expectEqual(sda_pin.index(), fake.twim.PSEL.SDA.read().PIN);
        const after_apply = fake.bus.now;
        try expect_shared_dma_cleared();
        try twim.deinit();
        try std.testing.expectEqual(after_apply, fake.bus.now);
    }
}

test "completed SPIM to TWIM handoff leaves no pending recovery" {
    const fake = serial_test;
    fake.reset(.spim);
    try spim.num(0).write_blocking("w", .from_us(200));
    try std.testing.expectEqual(@as(u32, 0), fake.spi.EVENTS_STOPPED.raw);

    const now = fake.bus.now;
    const twim = i2cdma.num(0);
    try twim.apply(.{ .scl_pin = gpio.num(0, 8), .sda_pin = gpio.num(0, 9) });
    try twim.wait_for_dma();
    try std.testing.expectEqual(now, fake.bus.now);
    try expect_shared_dma_cleared();
    try twim.deinit();
}

test "completed TWIM to SPIM handoff leaves no pending recovery" {
    const fake = serial_test;
    fake.reset(.twim);
    fake.bus.twim_completion = .stopped;
    var dst: [1]u8 = undefined;
    try i2cdma.num(0).read_blocking(@fromBackingInt(0x42), &dst, .from_us(150));

    const now = fake.bus.now;
    const spi = spim.num(0);
    try spi.apply(.{ .sck_pin = gpio.num(0, 5) });
    try spi.wait_for_dma();
    try std.testing.expectEqual(now, fake.bus.now);
    try expect_shared_dma_cleared();
    try spi.deinit();
}

fn expect_shared_dma_cleared() !void {
    const regs = serial_test.spi;
    try std.testing.expectEqual(@as(u32, 0), regs.RXD.PTR.raw);
    try std.testing.expectEqual(@as(u32, 0), regs.TXD.PTR.raw);
    try std.testing.expectEqual(@as(u32, 0), regs.RXD.MAXCNT.raw);
    try std.testing.expectEqual(@as(u32, 0), regs.TXD.MAXCNT.raw);
}

test "shared recovery ignores programmed DMA registers without BusStuck" {
    const fake = serial_test;
    for ([_]fake.Mode{ .spim, .twim }) |mode| {
        fake.reset(mode);
        fake.spi.TXD.PTR.raw = 0x2000_0000;
        fake.spi.TXD.MAXCNT.raw = 1;
        try wait_for_shared_dma(0);
        try std.testing.expectEqual(@as(u64, 0), fake.bus.now);
        try std.testing.expectEqual(@as(u32, 0x2000_0000), fake.spi.TXD.PTR.raw);
        try std.testing.expectEqual(@as(u32, 1), fake.spi.TXD.MAXCNT.raw);
    }
}

test "TWI reset preserves shared instances with pending EasyDMA recovery" {
    try check_twi_mode_switch(.reset);
}

test "TWI guards reserved addresses until the shared EasyDMA transfer stops" {
    const fake = serial_test;
    const twi = i2c.num(0);
    const reserved: i2c.Address = @fromBackingInt(0x78);
    const valid: i2c.Address = @fromBackingInt(0x42);
    var dst: [1]u8 = undefined;
    for ([_]fake.Mode{ .spim, .twim }) |mode| {
        fake.reset(mode);
        switch (mode) {
            .spim => {
                fake.bus.spim_complete_at = 300;
                fake.bus.spim_stops = false;
                try std.testing.expectError(error.BusStuck, spim.num(0).write_blocking("w", .from_us(100)));
            },
            .twim => {
                fake.bus.twim_stops = false;
                try std.testing.expectError(error.BusStuck, i2cdma.num(0).read_blocking(valid, &dst, .from_us(100)));
            },
            .twi => unreachable,
        }
        const enable = fake.twi.ENABLE.raw;
        const address = fake.twi.ADDRESS.raw;
        try std.testing.expectError(error.BusStuck, twi.read_blocking(reserved, &dst, .from_us(100)));
        switch (mode) {
            .spim => {
                fake.spi.EVENTS_STOPPED.raw = 1;
                fake.spi.EVENTS_END.raw = 1;
            },
            .twim => fake.twim.EVENTS_STOPPED.raw = 1,
            .twi => unreachable,
        }
        try std.testing.expectError(error.IllegalAddress, twi.read_blocking(reserved, &dst, .from_us(100)));
        try std.testing.expectEqual(null, pending_dma_stop[0]);
        try std.testing.expectEqual(enable, fake.twi.ENABLE.raw);
        try std.testing.expectEqual(address, fake.twi.ADDRESS.raw);
    }
}

fn check_twi_mode_switch(comptime action: enum { apply, reset }) !void {
    const fake = serial_test;
    const twi = i2c.num(0);
    const scl_pin = gpio.num(0, 8);
    const sda_pin = gpio.num(0, 9);
    var dst: [1]u8 = undefined;

    for ([_]fake.Mode{ .spim, .twim }) |mode| {
        fake.reset(mode);
        switch (mode) {
            .spim => {
                fake.bus.spim_complete_at = 300;
                fake.bus.spim_stops = false;
                try std.testing.expectError(error.BusStuck, spim.num(0).write_blocking("w", .from_us(100)));
                fake.spi.EVENTS_STOPPED.raw = 1;
            },
            .twim => {
                fake.bus.twim_stops = false;
                try std.testing.expectError(error.BusStuck, i2cdma.num(0).read_blocking(@fromBackingInt(0x42), &dst, .from_us(100)));
            },
            .twi => unreachable,
        }
        const enable = fake.twi.ENABLE.raw;
        const scl = fake.twi.PSEL.SCL.raw;
        const sda = fake.twi.PSEL.SDA.raw;

        switch (action) {
            .apply => try std.testing.expectError(error.BusStuck, twi.apply(.{ .scl_pin = scl_pin, .sda_pin = sda_pin })),
            .reset => twi.reset(),
        }
        try std.testing.expectEqual(enable, fake.twi.ENABLE.raw);
        try std.testing.expectEqual(scl, fake.twi.PSEL.SCL.raw);
        try std.testing.expectEqual(sda, fake.twi.PSEL.SDA.raw);

        switch (mode) {
            .spim => fake.spi.EVENTS_END.raw = 1,
            .twim => fake.twim.EVENTS_STOPPED.raw = 1,
            .twi => unreachable,
        }
        switch (action) {
            .apply => {
                try twi.apply(.{ .scl_pin = scl_pin, .sda_pin = sda_pin });
                try std.testing.expectEqual(.Enabled, fake.twi.ENABLE.read().ENABLE);
                try std.testing.expectEqual(scl_pin.index(), fake.twi.PSEL.SCL.read().PIN);
            },
            .reset => {
                twi.reset();
                try std.testing.expectEqual(.Disabled, fake.twi.ENABLE.read().ENABLE);
                try std.testing.expectEqual(@as(u32, 0xFFFFFFFF), fake.twi.PSEL.SCL.raw);
            },
        }
    }
}

test "hal tests" {
    _ = @import("usb_tests.zig");
    _ = clocks;
    _ = ecb;
    _ = gpio;
    _ = i2c;
    _ = i2cdma;
    _ = ppi;
    _ = spim;
    _ = time;
    _ = uart;
    _ = usbd;

    _ = drivers;
}

comptime {
    if (microzig.options.hal.ble) {
        if (@import("builtin").is_test) {
            _ = ble;
            _ = ppi;
        } else {
            microzig.cpu.memory.export_symbols();
        }
    }
}
