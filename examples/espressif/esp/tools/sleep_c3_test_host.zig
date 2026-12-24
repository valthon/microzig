//! Host bus for the generated ESP32-C3 register layout.
pub const chip = @import("chip");
pub const config = .{ .chip_name = "ESP32-C3" };
pub const drivers = @import("drivers");
pub const cpu = struct {
    pub const TrapFrame = opaque {};
};

pub const usb_sleep_trace = struct {
    pub var active = false;
    pub const reset_address = 13;

    pub fn read_conf0() @TypeOf(chip.peripherals.USB_DEVICE.CONF0.read()) {
        return chip.peripherals.USB_DEVICE.CONF0.read();
    }

    pub fn detach_hold() void {
        testing_rom.delay_us(10_000);
    }

    pub fn reset_wait() void {
        append(reset_address, 0, false);
    }
};

pub const mmio = @This();
const rtc = chip.peripherals.RTC_CNTL;
const gpio = chip.peripherals.GPIO;
const mux = chip.peripherals.IO_MUX;
pub const hal = struct {
    pub const rom = testing_rom;
    pub const clocks = struct {
        pub const Error = error{InvalidCpuClockFrequency};
    };
};

pub const Access = struct { address: usize, value: u32, write: bool, pending_before_ack: u32 = 0 };
pub var log: [512]Access = undefined;
pub var len: usize = 0;
var values: [0x100000 / 4]u32 = undefined;
pub var reset_reason: u32 = 0;
// Default registers select undivided XTAL. A distinct ROM rate detects
// rollback that recomputes the nominal 40 MHz instead of restoring the caller.
pub const initial_rom_cpu_ticks_per_us: u32 = 41;
pub var rom_cpu_ticks_per_us: u32 = initial_rom_cpu_ticks_per_us;
pub var sleep_status: u32 = 0;
pub var reject_on_final_read = false;
pub var expire_after_strobe = false;
pub var gpio_latch_on_alarm_load: u6 = 0;
pub var rising_edge_before_pin_write: ?u5 = null;
pub var gpio_status: []const u6 = &.{};
var gpio_status_index: usize = 0;
pub var request_live = false;
var status_after_request: u8 = 0;
pub var parked = false;
pub var old_compare_expires_on_strobe = false;
pub var wake_delivered = false;
pub var interrupt_delivered = false;
var active_compare: u48 = 0;
var compare_programmed = false;
pub const fence_address = 1;
pub const park_address = 2;
pub const delay_address = 3;
pub const cpu_frequency_address = 4;
pub const bias_read_address = 5;
pub const bias_write_address = 6;
pub const reset_reason_address = 7;
pub const tag_address = 8;
pub const mask_address = 9;
pub const complement_address = 10;
pub const breadcrumb_token_address = 11;
pub const breadcrumb_tag_address = 12;

pub var digital: []const u32 = &.{};
var digital_index: usize = 0;
pub var ticks: u48 = 0;

pub fn reset() void {
    reset_with_raw(0);
}

pub fn reset_with_raw(pending: u32) void {
    @memset(&values, 0);
    usb_sleep_trace.active = false;
    len = 0;
    reset_reason = 0;
    rom_cpu_ticks_per_us = initial_rom_cpu_ticks_per_us;
    sleep_status = 0;
    reject_on_final_read = false;
    expire_after_strobe = false;
    gpio_latch_on_alarm_load = 0;
    rising_edge_before_pin_write = null;
    gpio_status = &.{};
    gpio_status_index = 0;
    request_live = false;
    status_after_request = 0;
    parked = false;
    old_compare_expires_on_strobe = false;
    active_compare = 0;
    compare_programmed = false;
    wake_delivered = false;
    interrupt_delivered = false;
    digital = &.{};
    digital_index = 0;
    ticks = 0;
    seed(&rtc.INT_RAW_RTC, pending);
}

pub fn seed(addr: anytype, value: u32) void {
    values[index(@intFromPtr(addr))] = value;
}

pub fn peek(addr: anytype) u32 {
    return values[index(@intFromPtr(addr))];
}

fn index(address: usize) usize {
    return (address - 0x60000000) / 4;
}

pub fn append(address: usize, value: u32, write: bool) void {
    log[len] = .{ .address = address, .value = value, .write = write };
    len += 1;
}

pub fn fence() void {
    append(fence_address, 0, true);
}

pub fn park() void {
    parked = true;
    append(park_address, 0, false);
}

fn latch_sleep(bits: u32) void {
    seed(&rtc.INT_RAW_RTC, peek(&rtc.INT_RAW_RTC) | bits);
    if (bits & 2 != 0) {
        seed(&rtc.SLP_REJECT_CAUSE, @bitCast(@as(@TypeOf(rtc.SLP_REJECT_CAUSE.read()), .{ .REJECT_CAUSE = 4 })));
    }
}

pub fn rtc_domain_reset(reason: u32) void {
    @memset(&values, 0);
    active_compare = 0;
    compare_programmed = false;
    request_live = false;
    sleep_status = 0;
    reject_on_final_read = false;
    expire_after_strobe = false;
    reset_reason = reason;
}

pub fn advance_to(time: u48) void {
    if (time != active_compare) return;
    seed(&rtc.INT_RAW_RTC, peek(&rtc.INT_RAW_RTC) | (1 << 10));
    wake_delivered = (peek(&rtc.WAKEUP_STATE) & (8 << 15)) != 0;
    interrupt_delivered = (peek(&rtc.INT_ENA_RTC) & (1 << 10)) != 0;
}

pub fn seed_compare(time: u48) void {
    active_compare = time;
}

pub fn Mmio(comptime Packed: type) type {
    return packed struct(u32) {
        const Self = @This();
        raw: u32,
        pub const underlying_type = Packed;

        pub inline fn read(self: *volatile Self) Packed {
            const address = @intFromPtr(self);
            var value = peek(self);
            if (address == @intFromPtr(&gpio.IN) and digital_index < digital.len) {
                value = digital[digital_index];
                digital_index += 1;
            }
            if (address == @intFromPtr(&rtc.INT_RAW_RTC)) {
                if (request_live) {
                    status_after_request +|= 1;
                    if (reject_on_final_read and status_after_request == 2) latch_sleep(2);
                }
                value = peek(self);
                // Keep the first read of a run of identical terminal polls.
                if (request_live and len != 0 and log[len - 1].address == address and
                    !log[len - 1].write and log[len - 1].value == value)
                    return @bitCast(value);
            }
            if (address == @intFromPtr(&rtc.GPIO_WAKEUP) and gpio_status_index < gpio_status.len) {
                // Advance the detector stimulus only on bracketed input reads.
                if (digital_index >= 2 + gpio_status_index * 2) {
                    value |= gpio_status[gpio_status_index];
                    seed(self, value);
                    gpio_status_index += 1;
                }
            }
            append(address, value, false);
            return @bitCast(value);
        }

        pub inline fn write_raw(self: *volatile Self, value: u32) void {
            const address = @intFromPtr(self);
            append(address, value, true);
            const previous = peek(self);
            if (rising_edge_before_pin_write) |pin| {
                if (address == @intFromPtr(&gpio.PIN[pin])) {
                    const cfg: @TypeOf(gpio.PIN[0].read()) = @bitCast(previous);
                    if (cfg.PIN_INT_TYPE == 1)
                        seed(&gpio.STATUS, peek(&gpio.STATUS) | (@as(u32, 1) << pin));
                    rising_edge_before_pin_write = null;
                }
            }
            seed(self, value);
            if (address == @intFromPtr(&gpio.OUT_W1TS)) seed(&gpio.OUT, peek(&gpio.OUT) | value);
            if (address == @intFromPtr(&gpio.OUT_W1TC)) seed(&gpio.OUT, peek(&gpio.OUT) & ~value);
            if (address == @intFromPtr(&gpio.ENABLE_W1TS)) seed(&gpio.ENABLE, peek(&gpio.ENABLE) | value);
            if (address == @intFromPtr(&gpio.ENABLE_W1TC)) seed(&gpio.ENABLE, peek(&gpio.ENABLE) & ~value);
            if (address == @intFromPtr(&gpio.STATUS_W1TC)) seed(&gpio.STATUS, peek(&gpio.STATUS) & ~value);
            for (0..22) |pin| {
                if (address != @intFromPtr(&gpio.PIN[pin])) continue;
                const cfg: @TypeOf(gpio.PIN[0].read()) = @bitCast(value);
                const bit = @as(u32, 1) << @as(u5, @intCast(pin));
                const high = peek(&gpio.IN) & bit != 0;
                if ((cfg.PIN_INT_TYPE == 5 and high) or (cfg.PIN_INT_TYPE == 4 and !high))
                    seed(&gpio.STATUS, peek(&gpio.STATUS) | bit);
            }
            for (0..6) |pin| {
                if (address != @intFromPtr(&mux.GPIO[pin])) continue;
                const before: @TypeOf(mux.GPIO[0].read()) = @bitCast(previous);
                const after: @TypeOf(before) = @bitCast(value);
                const cfg: @TypeOf(gpio.PIN[0].read()) = @bitCast(peek(&gpio.PIN[pin]));
                // Model an unloaded input falling when its pull changes polarity.
                if (before.FUN_WPU == 1 and after.FUN_WPD == 1 and cfg.PIN_INT_TYPE == 2)
                    seed(&gpio.STATUS, peek(&gpio.STATUS) | (@as(u32, 1) << @intCast(pin)));
            }
            if (address == @intFromPtr(&rtc.PAD_HOLD)) {
                // Model a rising edge when a held, disabled output is released high.
                const released_high = previous & ~value & peek(&gpio.ENABLE) & peek(&gpio.OUT);
                for (0..6) |pin| {
                    const bit = @as(u32, 1) << @intCast(pin);
                    if (released_high & bit == 0) continue;
                    const cfg: @TypeOf(gpio.PIN[0].read()) = @bitCast(peek(&gpio.PIN[pin]));
                    if (cfg.PIN_INT_TYPE == 1)
                        seed(&gpio.STATUS, peek(&gpio.STATUS) | bit);
                }
            }
            if (address == @intFromPtr(&rtc.STATE0)) {
                const state: @TypeOf(rtc.STATE0.read()) = @bitCast(value);
                request_live = state.SLEEP_EN != 0;
                if (request_live) latch_sleep(sleep_status);
                if (state.RTC_SLP_REJECT_CAUSE_CLR != 0) seed(&rtc.SLP_REJECT_CAUSE, 0);
                seed(self, value & ~(@as(u32, 1) << @bitOffsetOf(@TypeOf(state), "RTC_SLP_REJECT_CAUSE_CLR")));
            }
            if (address == @intFromPtr(&rtc.GPIO_WAKEUP)) {
                const status = if (value & (1 << 6) == 0) previous & 63 else 0;
                seed(self, (value & ~@as(u32, 127)) | status);
            }
            if (address == @intFromPtr(&rtc.SLP_TIMER1) and value & (1 << 16) != 0) {
                if (old_compare_expires_on_strobe) {
                    advance_to(active_compare);
                    old_compare_expires_on_strobe = false;
                }
                seed(&rtc.GPIO_WAKEUP, peek(&rtc.GPIO_WAKEUP) | gpio_latch_on_alarm_load);
                gpio_latch_on_alarm_load = 0;
                compare_programmed = true;
                active_compare = @as(u48, value & 0xffff) << 32 | peek(&rtc.SLP_TIMER0);
            }
            if (address == @intFromPtr(&rtc.INT_CLR_RTC)) {
                log[len - 1].pending_before_ack = peek(&rtc.INT_RAW_RTC);
                seed(&rtc.INT_RAW_RTC, peek(&rtc.INT_RAW_RTC) & ~value);
            }
        }

        pub inline fn write(self: *volatile Self, value: Packed) void {
            self.write_raw(@bitCast(value));
        }

        pub inline fn modify(self: *volatile Self, fields: anytype) void {
            var value = self.read();
            inline for (@typeInfo(@TypeOf(fields)).@"struct".field_names) |field| {
                @field(value, field) = @field(fields, field);
            }
            self.write(value);
        }
    };
}

pub const interrupt = struct {
    pub fn enter_critical_section() @This() {
        return .{};
    }
    pub fn leave(_: @This()) void {}
};

pub const testing_rom = struct {
    pub const functions = @This();
    pub fn get_reset_reason() u32 {
        append(reset_reason_address, reset_reason, false);
        return reset_reason;
    }

    pub fn ets_delay_us(us: u32) void {
        append(delay_address, us, false);
        const elapsed: u48 = if (us == 10_000) 1500 else if (request_live) 150 else 1;
        const alarm_distance = active_compare -% ticks;
        if (us == 10_000 and compare_programmed and alarm_distance != 0 and alarm_distance <= elapsed)
            advance_to(active_compare);
        ticks +%= elapsed;
        seed(&rtc.TIME_LOW0, @truncate(ticks));
        seed(&rtc.TIME_HIGH0, @intCast(ticks >> 32));
        if (compare_programmed and (expire_after_strobe or active_compare == ticks)) {
            expire_after_strobe = false;
            advance_to(active_compare);
        }
    }
    pub const delay_us = ets_delay_us;

    pub fn ets_get_cpu_frequency() u32 {
        append(cpu_frequency_address, rom_cpu_ticks_per_us, false);
        return rom_cpu_ticks_per_us;
    }

    pub fn ets_update_cpu_frequency(ticks_per_us: u32) void {
        rom_cpu_ticks_per_us = ticks_per_us;
        append(cpu_frequency_address, ticks_per_us, true);
    }

    fn bias_selector(block: u8, host: u8, reg: u8, high: u8, low: u8) u32 {
        return @as(u32, block) << 24 | @as(u32, host) << 21 | @as(u32, reg) << 14 |
            @as(u32, high) << 11 | @as(u32, low) << 8;
    }

    pub fn regi2c_read_mask(block: u8, host: u8, reg: u8, high: u8, low: u8) u8 {
        append(bias_read_address, bias_selector(block, host, reg, high, low), false);
        return 0;
    }

    pub fn regi2c_write_mask(block: u8, host: u8, reg: u8, high: u8, low: u8, value: u8) void {
        append(bias_write_address, bias_selector(block, host, reg, high, low) | value, true);
    }
    pub const esp_rom_regi2c_write_mask = regi2c_write_mask;

    pub fn regi2c_write(block: u8, host: u8, reg: u8, value: u8) void {
        regi2c_write_mask(block, host, reg, 7, 0, value);
    }
};

pub fn next(start: usize, addr: anytype, write: bool) !usize {
    for (log[start..len], start..) |access, i| {
        if (access.address == @intFromPtr(addr) and access.write == write) return i;
    }
    return error.MissingRegisterAccess;
}

pub fn writes(addr: anytype) usize {
    var n: usize = 0;
    for (log[0..len]) |access| {
        if (access.address == @intFromPtr(addr) and access.write) n += 1;
    }
    return n;
}

/// Host endpoints for exercising the retain image around the sleep handoff.
pub const bench_hal = struct {
    pub const rom = testing_rom;
    pub const time = struct {
        pub fn sleep_ms(ms: u32) void {
            ticks += @as(u48, ms) * 150;
        }
    };
    pub const usb_serial_jtag = struct {
        pub const logger = struct {
            const Duration = struct {
                pub fn from_ms(_: u32) @This() {
                    return .{};
                }
            };
            pub fn write_diagnostic(_: []const u8, _: Duration) error{ Busy, Timeout }!void {}
        };
    };
    pub const wdt = struct {
        pub const RtcStage = struct { action: enum { off, reset_system }, timeout: u32 };
        pub const Rtc = struct {
            pub fn configure(stages: [4]RtcStage) void {
                rtc.WDTCONFIG1.write(.{ .WDT_STG0_HOLD = stages[0].timeout });
                rtc.WDTCONFIG0.modify(.{ .WDT_EN = 1, .WDT_STG0 = 4 });
            }
            pub fn disable() void {
                rtc.WDTCONFIG0.write_raw(0);
            }
        };
    };
    pub const sleep = struct {
        const api = @import("bench-sleep-api");
        pub const BootCause = api.BootCause;
        pub const Config = api.Config;
        pub const Deep_GPIO_Wake = api.Deep_GPIO_Wake;
        pub const Diagnostics = api.Diagnostics;
        pub const Error = api.Error;
        pub const Bench = api.Bench;
        pub const retained_section = api.retained_section;
        pub var on_entry: *const fn (Config) void = undefined;

        pub fn rtc_ticks() u48 {
            return ticks;
        }

        pub fn enter_deep_sleep(cfg: Config) api.Error!noreturn {
            return enter_deep_sleep_bench(cfg, null);
        }

        pub fn enter_deep_sleep_bench(cfg: Config, _: ?Bench) api.Error!noreturn {
            on_entry(cfg);
            return error.Rejected;
        }
    };
};
