//! Record the ESP32-H2 sleep transaction against the generated register types.
const std = @import("std");
pub const chip = @import("chip");
pub const drivers = @import("drivers");
pub const mmio = @This();
pub const config = .{ .chip_name = "ESP32-H2" };
pub const options = .{ .hal = .{ .radio = .{ .radios = .{ .ble = false } } } };
const p = chip.peripherals;

const Word = struct { address: usize, value: u32 };
var words: [256]Word = undefined;
var count: usize = 0;
var ticks: u48 = 0;
var usb_writes: usize = 0;
pub var conf0_reads: usize = 0;
var pads_at_request: ?@TypeOf(p.USB_DEVICE.CONF0.read()) = null;
pub var alarm_drained = false;
pub var stall_alarm_after_request = false;
pub var stall_alarm = false;
pub var expire_and_stall_after_arm = false;
var parked = false;
pub var test_pin_record: u32 = 0;
pub var inject_ext1_at_request = false;
pub var inject_gpio_at_request = false;
pub var block_pad_clock = false;
pub var terminal_wake = false;
var last_access: ?struct { address: usize, write: bool } = null;
var pad_write_last = false;

pub const interrupt = struct {
    pub fn enter_critical_section() @This() {
        return .{};
    }
    pub fn leave(_: @This()) void {}
    pub fn globally_enabled() bool {
        return false;
    }
};

pub const cpu = struct {
    pub const TrapFrame = opaque {};
    pub const csr = struct {
        pub const mpccr = struct {
            pub fn read() u32 {
                return @truncate(ticks);
            }
        };
    };
};

pub const testing_rom = struct {
    pub const functions = @This();
    pub fn ets_get_cpu_frequency() u32 {
        return 32;
    }
    pub fn ets_update_cpu_frequency(_: u32) void {}
    pub fn ets_delay_us(_: u32) void {}
    pub const delay_us = ets_delay_us;
    pub fn Cache_Suspend_ICache() u32 {
        return 0;
    }
    pub fn Cache_Resume_ICache(_: u32) void {}
};

// clocks/esp32_h2.zig calls the ROM symbol directly when it latches a bus update.
export fn ets_update_cpu_frequency(_: u32) void {}

fn store(address: usize, value: u32) void {
    for (words[0..count]) |*word| {
        if (word.address == address) {
            word.value = value;
            return;
        }
    }
    words[count] = .{ .address = address, .value = value };
    count += 1;
}

pub fn Mmio(comptime Packed: type) type {
    return packed struct(u32) {
        const Self = @This();
        pub const underlying_type = Packed;
        raw: u32,

        pub fn read(self: *volatile Self) Packed {
            last_access = .{ .address = @intFromPtr(self), .write = false };
            if (@intFromPtr(self) == @intFromPtr(&p.USB_DEVICE.CONF0)) conf0_reads += 1;
            for (words[0..count]) |word|
                if (word.address == @intFromPtr(self)) return @bitCast(word.value);
            return @bitCast(@as(u32, 0));
        }

        pub fn write_raw(self: *volatile Self, value: u32) void {
            const address = @intFromPtr(self);
            const previous = last_access;
            defer last_access = .{ .address = address, .write = true };
            if (address == @intFromPtr(&p.LP_TIMER.UPDATE)) {
                if (!stall_alarm and (!stall_alarm_after_request or pads_at_request == null)) ticks +%= 1;
                store(@intFromPtr(&p.LP_TIMER.MAIN_BUF0_LOW), @truncate(ticks));
            }
            if (address == @intFromPtr(&p.TIMG0.RTCCALICFG)) {
                const cal: @TypeOf(p.TIMG0.RTCCALICFG.read()) = @bitCast(value);
                if (cal.RTC_CALI_START != 0) {
                    const measured: @TypeOf(p.TIMG0.RTCCALICFG1.read()) = .{
                        .RTC_CALI_VALUE = if (cal.RTC_CALI_CLK_SEL == 0) 218_453 else 4096,
                    };
                    store(@intFromPtr(&p.TIMG0.RTCCALICFG1), @bitCast(measured));
                }
            }
            if (address == @intFromPtr(&p.PCR.BUS_CLK_UPDATE)) return;
            if (block_pad_clock and address == @intFromPtr(&p.LP_PERI.CLK_EN)) return;
            if (address == @intFromPtr(&p.USB_DEVICE.CONF0)) usb_writes += 1;
            if (address == @intFromPtr(&p.PMU.SLP_WAKEUP_CNTL0)) {
                pad_write_last = if (previous) |access| access.write and access.address == @intFromPtr(&p.USB_DEVICE.CONF0) else false;
                for (words[0..count]) |word| {
                    if (word.address == @intFromPtr(&p.USB_DEVICE.CONF0)) {
                        pads_at_request = @bitCast(word.value);
                        break;
                    }
                } else pads_at_request = @bitCast(@as(u32, 0));
                alarm_drained = false;
                parked = false;
                if (inject_ext1_at_request) {
                    var ext = p.LP_AON.EXT_WAKEUP_CNTL.read();
                    ext.EXT_WAKEUP_STATUS = 2;
                    store(@intFromPtr(&p.LP_AON.EXT_WAKEUP_CNTL), @bitCast(ext));
                }
                if (inject_gpio_at_request)
                    p.GPIO.STATUS.modify(.{ .INTERRUPT = (1 << 8) | (1 << 9) });
                p.PMU.INT_RAW.modify(.{
                    .SOC_WAKEUP_INT_RAW = @intFromBool(terminal_wake),
                    .SOC_SLEEP_REJECT_INT_RAW = @intFromBool(!terminal_wake),
                });
            }
            if (address == @intFromPtr(&p.PMU.SLP_WAKEUP_CNTL4)) {
                const clear: @TypeOf(p.PMU.SLP_WAKEUP_CNTL4.read()) = @bitCast(value);
                if (clear.SLP_REJECT_CAUSE_CLR != 0) p.PMU.SLP_WAKEUP_STATUS1.modify(.{ .REJECT_CAUSE = 0 });
            }
            if (address == @intFromPtr(&p.PMU.HP_INT_CLR)) {
                const clear: @TypeOf(p.PMU.HP_INT_CLR.read()) = @bitCast(value);
                if (clear.SOC_WAKEUP_INT_CLR != 0) p.PMU.INT_RAW.modify(.{ .SOC_WAKEUP_INT_RAW = 0 });
                if (clear.SOC_SLEEP_REJECT_INT_CLR != 0) p.PMU.INT_RAW.modify(.{ .SOC_SLEEP_REJECT_INT_RAW = 0 });
            }
            if (address == @intFromPtr(&p.LP_TIMER.TAR0_HIGH)) {
                const target: @TypeOf(p.LP_TIMER.TAR0_HIGH.read()) = @bitCast(value);
                if (target.MAIN_TIMER_TAR_EN0 == 0 and (pads_at_request != null or stall_alarm)) {
                    parked = true;
                    p.LP_TIMER.INT_RAW.modify(.{ .SOC_WAKEUP_INT_RAW = 1 });
                }
                if (target.MAIN_TIMER_TAR_EN0 != 0 and expire_and_stall_after_arm) {
                    ticks +%= 1;
                    stall_alarm = true;
                }
            }
            if (address == @intFromPtr(&p.LP_TIMER.INT_CLR)) {
                alarm_drained = true;
                p.LP_TIMER.INT_RAW.modify(.{ .SOC_WAKEUP_INT_RAW = 0 });
            }
            if (address == @intFromPtr(&p.LP_AON.EXT_WAKEUP_CNTL)) {
                var ext: @TypeOf(p.LP_AON.EXT_WAKEUP_CNTL.read()) = @bitCast(value);
                ext.EXT_WAKEUP_STATUS = if (ext.EXT_WAKEUP_STATUS_CLR != 0) 0 else p.LP_AON.EXT_WAKEUP_CNTL.read().EXT_WAKEUP_STATUS;
                ext.EXT_WAKEUP_STATUS_CLR = 0;
                store(address, @bitCast(ext));
                return;
            }
            if (address == @intFromPtr(&p.GPIO.STATUS_W1TC)) {
                p.GPIO.STATUS.modify(.{ .INTERRUPT = p.GPIO.STATUS.read().INTERRUPT & ~value });
            }
            store(address, value);
        }

        pub fn write(self: *volatile Self, value: Packed) void {
            self.write_raw(@bitCast(value));
        }

        pub fn modify(self: *volatile Self, fields: anytype) void {
            var value = self.read();
            inline for (@typeInfo(@TypeOf(fields)).@"struct".field_names) |field|
                @field(value, field) = @field(fields, field);
            self.write(value);
        }
    };
}

pub const usb_sleep_trace = struct {
    pub var active = false;
    var holds: usize = 0;
    var resets: usize = 0;
    var dirty_wait: bool = false;

    pub fn read_conf0() @TypeOf(p.USB_DEVICE.CONF0.read()) {
        return p.USB_DEVICE.CONF0.read();
    }

    fn record_wait() void {
        dirty_wait = dirty_wait or !parked or (!stall_alarm_after_request and !alarm_drained) or pads_at_request == null or
            p.LP_WDT.CONFIG0.read().WDT_EN != 0 or
            p.PMU.SLP_WAKEUP_CNTL1.read().SLP_REJECT_EN != 0 or
            p.PMU.SLP_WAKEUP_CNTL2.read().WAKEUP_ENA != 0 or
            p.LP_AON.EXT_WAKEUP_CNTL.read().EXT_WAKEUP_STATUS != 0 or
            p.GPIO.STATUS.read().INTERRUPT & (1 << 8) != 0 or
            (!stall_alarm_after_request and p.LP_TIMER.INT_RAW.read().SOC_WAKEUP_INT_RAW != 0) or
            p.PMU.INT_RAW.read().SOC_SLEEP_REJECT_INT_RAW != 0;
    }

    pub fn detach_hold() void {
        holds += 1;
        record_wait();
    }

    pub fn reset_wait() void {
        resets += 1;
        record_wait();
    }
};

pub fn setup_sleep_fixture() void {
    count = 0;
    ticks = 0;
    pads_at_request = null;
    terminal_wake = false;
    pad_write_last = false;
    alarm_drained = false;
    stall_alarm_after_request = false;
    stall_alarm = false;
    expire_and_stall_after_arm = false;
    parked = false;
    inject_ext1_at_request = false;
    inject_gpio_at_request = false;
    block_pad_clock = false;
    usb_sleep_trace.holds = 0;
    usb_sleep_trace.resets = 0;
    usb_sleep_trace.dirty_wait = false;
    p.USB_DEVICE.CONF0.write(.{ .USB_PAD_ENABLE = 1, .DP_PULLUP = 1 });
    usb_writes = 0;
    conf0_reads = 0;
    p.PMU.HP_SLEEP_LP_CK_POWER.modify(.{ .HP_SLEEP_XPD_FOSC_CLK = 1 });
    p.PCR.TIMERGROUP0_CONF.modify(.{ .TG0_CLK_EN = 1 });
    p.TIMG0.RTCCALICFG.modify(.{ .RTC_CALI_RDY = 1 });
    p.TIMG0.RTCCALICFG1.modify(.{ .RTC_CALI_VALUE = 230_000 });
    p.I2C_ANA_MST.ANA_CONF0.modify(.{ .BBPLL_CAL_DONE = 1 });
}

pub fn expect_usb_recovery(host_counted: bool) !void {
    const expect = std.testing;
    try expect.expectEqual(@as(@TypeOf(p.USB_DEVICE.CONF0.read()), .{
        .USB_PAD_ENABLE = 0,
        .PAD_PULL_OVERRIDE = 1,
        .DP_PULLUP = 0,
        .DP_PULLDOWN = 1,
        .DM_PULLUP = 0,
        .DM_PULLDOWN = 0,
    }), pads_at_request.?);
    try expect.expectEqual(1, usb_sleep_trace.holds);
    try expect.expectEqual(@as(usize, @intFromBool(host_counted)), usb_sleep_trace.resets);
    try expect.expect(pad_write_last);
    try expect.expect(!usb_sleep_trace.dirty_wait);
    try expect.expectEqual(1, p.USB_DEVICE.CONF0.read().USB_PAD_ENABLE);
}

pub fn expect_usb_untouched() !void {
    try std.testing.expectEqual(null, pads_at_request);
    try expect_usb_no_writes_or_waits(0);
}

pub fn expect_usb_no_writes_or_waits(setup_writes: usize) !void {
    try std.testing.expectEqual(setup_writes, usb_writes);
    try std.testing.expectEqual(0, usb_sleep_trace.holds);
    try std.testing.expectEqual(0, usb_sleep_trace.resets);
}
