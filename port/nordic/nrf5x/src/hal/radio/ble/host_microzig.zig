//! Host HAL boundaries used by the BLE and BLE-owned resource tests.
pub const config = .{ .chip_name = "nrf52840" };
pub const options = .{ .hal = .{ .ble = true, .ieee802154 = false } };
/// Marks this fixture for hal.zig: it has no serial peripheral registers.
pub const serial_registers = false;

pub const drivers = struct {
    pub const base = @import("drivers").base;
    pub const time = @import("drivers").time;
};

pub const hal = struct {
    pub const compatibility = struct {
        pub const chip = .nrf52840;
    };
    pub const clocks = struct {};
};

pub const cpu = struct {
    pub const Interrupt = enum { RTC1 };
    pub const interrupt = struct {
        pub fn enable(_: Interrupt) void {}
    };
    pub const atomic = struct {
        pub fn load(comptime T: type, ptr: *T, comptime ordering: @import("std").lang.AtomicOrder) T {
            return @atomicLoad(T, ptr, ordering);
        }
    };
};

pub const chip = struct {
    pub const peripherals = struct {
        pub const PPI = &ppi;
        pub const FICR = struct {
            pub var DEVICEADDR: [2]Register = @splat(.{});
        };
        pub const RTC1 = struct {
            pub var COUNTER: Register = .{};
            pub var INTENSET: Register = .{};
            pub var CC: [4]Register = @splat(.{});
            pub var TASKS_CLEAR: Register = .{};
            pub var TASKS_START: Register = .{};
        };
        pub const CLOCK = struct {
            pub var LFCLKSTAT: Register = .{};
        };
    };
    pub const types = struct {
        pub const peripherals = struct {
            pub const PPI = struct {
                CHEN: Register = .{},
                CHENSET: Register = .{},
                CHENCLR: Register = .{},
                CH: [20]struct { EEP: Register = .{}, TEP: Register = .{} } = @splat(.{}),
                FORK: [32]struct { TEP: Register = .{} } = @splat(.{}),
                CHG: [6]Register = @splat(.{}),
            };
        };
    };
};

pub var ppi: chip.types.peripherals.PPI = .{};

const Register = struct {
    raw: u32 = 0,

    pub fn read(self: Register) struct { COUNTER: u24, STATE: enum { Running, Stopped }, DEVICEADDR: u32 } {
        return .{ .COUNTER = @truncate(self.raw), .STATE = .Running, .DEVICEADDR = self.raw };
    }

    pub fn modify(_: *Register, comptime _: struct { COMPARE2: enum { Enabled }, OVRFLW: enum { Enabled } }) void {}

    pub fn write(self: *volatile Register, value: anytype) void {
        inline for (@typeInfo(@TypeOf(value)).@"struct".field_names) |field|
            self.raw = @intCast(@field(value, field));
    }

    pub fn write_raw(self: *volatile Register, value: u32) void {
        self.raw = value;
    }
};
