//! Register model for the ESP32-H2 clock tests: every write is logged in order.
pub const config = .{ .chip_name = "ESP32-H2" };
pub const options = .{ .hal = .{ .radio = .{ .radios = .{ .ble = false } } } };

pub const interrupt = struct {
    pub fn enter_critical_section() struct {
        pub fn leave(_: @This()) void {}
    } {
        return .{};
    }
};

pub const chip = struct {
    pub const types = struct {
        pub const peripherals = struct {
            pub const PCR = struct {
                /// Same names and values as patches/esp32_h2.zon.
                pub const CryptoClock = enum(u2) { xtal = 0, rc_fast = 1, pll_f64m = 2, pll_f96m = 3 };
            };
        };
    };
    pub const peripherals = .{ .PCR = .{
        .CPU_FREQ_CONF = Register(.cpu_divider, struct { CPU_DIV_NUM: u8 = 0 }){},
        .AHB_FREQ_CONF = Register(.ahb_divider, struct { AHB_DIV_NUM: u8 = 0 }){},
        .APB_FREQ_CONF = Register(.apb_divider, struct { APB_DECREASE_DIV_NUM: u8 = 0, APB_DIV_NUM: u8 = 0 }){},
        .SYSCLK_CONF = Register(.cpu_source, struct { SOC_CLK_SEL: u2 = 0 }){},
        .SEC_CONF = Register(.crypto_source, struct { SEC_CLK_SEL: types.peripherals.PCR.CryptoClock = .xtal }){},
        .BUS_CLK_UPDATE = Register(.latch, struct { BUS_CLOCK_UPDATE: u1 = 0 }){},
    } };
};

pub const clock_test = struct {
    pub const Name = enum { cpu_divider, ahb_divider, apb_divider, cpu_source, crypto_source, latch };
    /// `value` is the first field of the register after the write.
    pub const Event = struct { name: Name, value: u8 };

    /// Leaves the latch request pending, as a bus that never switches does.
    pub var latch_stuck = false;
    var events: [16]Event = undefined;
    var count: usize = 0;

    pub fn log() []const Event {
        return events[0..count];
    }

    pub fn clear_log() void {
        count = 0;
    }
};

fn Register(comptime name: clock_test.Name, comptime Fields: type) type {
    return struct {
        var fields: Fields = .{};

        pub fn read(_: @This()) Fields {
            return fields;
        }

        pub fn write(_: @This(), value: Fields) void {
            fields = value;
            const first = @field(value, @typeInfo(Fields).@"struct".field_names[0]);
            clock_test.events[clock_test.count] = .{
                .name = name,
                .value = if (@typeInfo(@TypeOf(first)) == .@"enum") @backingInt(first) else first,
            };
            clock_test.count += 1;
            if (name == .latch and !clock_test.latch_stuck) fields = .{};
        }

        pub fn modify(self: @This(), changes: anytype) void {
            var value = fields;
            inline for (@typeInfo(@TypeOf(changes)).@"struct".field_names) |field| {
                @field(value, field) = @field(changes, field);
            }
            self.write(value);
        }
    };
}
