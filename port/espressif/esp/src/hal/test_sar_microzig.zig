pub const config = .{ .chip_name = @import("sar-test-options").chip_name };
pub const chip = .{ .peripherals = .{
    .PCR = .{ .SARADC_CONF = Register.other, .SARADC_CLKM_CONF = Register.divider, .SAR_CLK_DIV = Register.other },
    .APB_SARADC = .{ .CTRL2 = Register.timer, .CTRL = Register.other, .SAR_PATT_TAB1 = Register.table1, .SAR_PATT_TAB2 = Register.table2 },
} };

pub const interrupt = struct {
    pub fn enter_critical_section() struct {
        pub fn leave(_: @This()) void {}
    } {
        return .{};
    }

    pub fn critical_sections(comptime _: anytype) type {
        return interrupt;
    }
};

const Register = enum {
    other,
    divider,
    timer,
    table1,
    table2,

    pub fn modify(reg: Register, fields: anytype) void {
        if (comptime @hasField(@TypeOf(fields), "SARADC_CLKM_DIV_NUM")) {
            if (reg == .divider and fields.SARADC_CLKM_DIV_NUM == 4) sar_test.record(.restore_divider);
        }
        if (comptime @hasField(@TypeOf(fields), "SARADC_TIMER_TARGET")) {
            if (reg == .timer and fields.SARADC_TIMER_EN == 1) sar_test.record(.start_timer);
        }
    }

    pub fn modify_one(reg: Register, comptime _: []const u8, value: u32) void {
        if (reg == .timer and value == 0) sar_test.record(.stop_timer);
        if (reg == .table1 and value == 0xffffff) sar_test.record(.reset_table1);
        if (reg == .table2 and value == 0xffffff) sar_test.record(.reset_table2);
    }

    pub fn read(_: Register) struct { SARADC_SAR_PATT_TAB1: u24 } {
        return .{ .SARADC_SAR_PATT_TAB1 = 0 };
    }
};

pub const sar_test = struct {
    pub const Error = error{ Timeout, VerificationFailed, DrainTimeout };
    pub const Event = union(enum) {
        analog: struct { reg: u8, msb: u3, lsb: u3, value: u8 },
        start_timer,
        stop_timer,
        reset_table1,
        reset_table2,
        restore_divider,
    };
    pub var fail_at: ?usize = null;
    pub var failure: Error = error.VerificationFailed;
    pub var fail_timestamp = false;
    pub var fail_adc = false;
    var writes: usize = 0;
    var events: [32]Event = undefined;
    var count: usize = 0;

    pub fn reset() void {
        count = 0;
        writes = 0;
        fail_at = null;
        failure = error.VerificationFailed;
        fail_timestamp = false;
        fail_adc = false;
    }

    pub fn log() []const Event {
        return events[0..count];
    }

    fn record(event: Event) void {
        events[count] = event;
        count += 1;
    }

    pub fn enable() void {}

    pub fn init_adc(comptime Adc: type) error{Timeout}!Adc {
        if (fail_adc) return error.Timeout;
        return .{ .calibration = null, .offset_codes = @splat(1600) };
    }

    pub fn write_mask_fallible(reg: u8, comptime msb: u3, comptime lsb: u3, value: u8) Error!void {
        record(.{ .analog = .{ .reg = reg, .msb = msb, .lsb = lsb, .value = value } });
        defer writes += 1;
        if (writes == fail_at) return failure;
    }

    pub fn timestamp() error{Timeout}!u52 {
        if (fail_timestamp) return error.Timeout;
        return 1;
    }
};
