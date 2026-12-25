//! Host register boundary for the PWM audio, WS2812 and touch drivers. Register fields and layout
//! come from regz. Every register access calls the hooks a test installs, which model the
//! peripherals and let time pass between any two accesses.
const std = @import("std");

pub const config = .{ .chip_name = "nrf52840" };
pub const options = .{ .hal = .{ .ble = false, .ieee802154 = false } };
/// Marks this fixture for hal.zig: it has no serial peripheral registers.
pub const serial_registers = false;
pub const drivers = @import("drivers");

pub const hal = struct {
    pub const compatibility = struct {
        pub const chip = .nrf52840;
    };
};

pub const chip = struct {
    pub const types = @import("registers").types;
    pub const peripherals = struct {
        pub const PWM0 = &fixture.pwm[0];
        pub const PWM1 = &fixture.pwm[1];
        pub const PWM2 = &fixture.pwm[2];
        pub const PWM3 = &fixture.pwm[3];
        pub const TIMER0 = &fixture.timer[0];
        pub const TIMER1 = &fixture.timer[1];
        pub const TIMER2 = &fixture.timer[2];
        pub const TIMER3 = &fixture.timer[3];
        pub const TIMER4 = &fixture.timer[4];
        pub const P0 = &fixture.port[0];
        pub const P1 = &fixture.port[1];
        pub const GPIOTE = &fixture.gpiote;
        pub const PPI = &fixture.ppi;
        pub const CLOCK = &fixture.clock;
    };
};

const regs = chip.types.peripherals;

pub const fixture = struct {
    pub var pwm: [4]regs.PWM0 = undefined;
    pub var timer: [5]regs.TIMER0 = undefined;
    pub var port: [2]regs.P0 = undefined;
    pub var gpiote: regs.GPIOTE = undefined;
    pub var ppi: regs.PPI = undefined;
    pub var clock: regs.CLOCK = undefined;

    /// Runs before every register access and at every barrier.
    pub var on_step: *const fn () void = &nothing;
    /// Runs after a register write, with the address of the register and its previous value.
    pub var on_write: *const fn (address: usize, value: u32, previous: u32) void = &no_write;
    pub var enabled_lines: std.EnumSet(cpu.Interrupt) = .empty;
    /// The NVIC keeps a request pending while its line is disabled.
    pub var pending_lines: std.EnumSet(cpu.Interrupt) = .empty;
    pub var masked = false;

    pub fn reset() void {
        pwm = std.mem.zeroes(@TypeOf(pwm));
        timer = std.mem.zeroes(@TypeOf(timer));
        port = std.mem.zeroes(@TypeOf(port));
        gpiote = std.mem.zeroes(@TypeOf(gpiote));
        ppi = std.mem.zeroes(@TypeOf(ppi));
        clock = std.mem.zeroes(@TypeOf(clock));
        on_step = &nothing;
        on_write = &no_write;
        enabled_lines = .empty;
        pending_lines = .empty;
        masked = false;
        set_crystal_running(true);
    }

    pub fn set_crystal_running(running: bool) void {
        clock.HFCLKSTAT.raw = if (running) 1 << 16 | 1 << 0 else 0;
    }

    fn nothing() void {}
    fn no_write(_: usize, _: u32, _: u32) void {}
};

pub const mmio = struct {
    pub fn Mmio(comptime Packed: type) type {
        const Int = @Int(.unsigned, @bitSizeOf(Packed));
        return packed struct(Int) {
            const Self = @This();
            pub const underlying_type = Packed;
            raw: Int,

            pub fn read(register: *volatile Self) Packed {
                fixture.on_step();
                return @bitCast(register.raw);
            }

            pub fn write(register: *volatile Self, value: Packed) void {
                register.write_raw(@bitCast(value));
            }

            pub fn write_raw(register: *volatile Self, value: Int) void {
                fixture.on_step();
                const previous = register.raw;
                register.raw = value;
                fixture.on_write(@intFromPtr(register), value, previous);
            }

            pub fn modify(register: *volatile Self, fields: anytype) void {
                var value = register.read();
                inline for (@typeInfo(@TypeOf(fields)).@"struct".field_names) |name|
                    @field(value, name) = @field(fields, name);
                register.write(value);
            }
        };
    }
};

pub const interrupt = struct {
    const CriticalSection = struct {
        was_masked: bool,

        pub fn leave(section: CriticalSection) void {
            fixture.masked = section.was_masked;
        }
    };

    pub fn enter_critical_section() CriticalSection {
        defer fixture.masked = true;
        return .{ .was_masked = fixture.masked };
    }
};

pub const cpu = struct {
    pub const Interrupt = enum { PWM0, PWM1, PWM2, PWM3, TIMER0, TIMER1, TIMER2, TIMER3, TIMER4, GPIOTE };

    pub fn dmb() void {
        fixture.on_step();
    }

    pub const interrupt = struct {
        pub fn enable(line: Interrupt) void {
            fixture.enabled_lines.insert(line);
        }

        pub fn disable(line: Interrupt) void {
            fixture.enabled_lines.remove(line);
        }

        pub fn clear_pending(line: Interrupt) void {
            fixture.pending_lines.remove(line);
        }
    };
};
