const mz = @import("microzig");
const hal = @import("../hal.zig");
const rules = @import("power_rules.zig");
const core = mz.cpu.peripherals;

pub const Bus = Access(if (@hasDecl(mz, "power_bus")) mz.power_bus else Volatile);

fn Value(comptime Pointer: type) type {
    const Register = @typeInfo(Pointer).pointer.child;
    return if (@typeInfo(Register) == .int) Register else Register.underlying_type;
}

fn Word(comptime Pointer: type) type {
    return @Int(.unsigned, @bitSizeOf(Value(Pointer)));
}

fn Access(comptime Backend: type) type {
    return struct {
        pub inline fn read(register: anytype) Value(@TypeOf(register)) {
            return @bitCast(read_raw(register));
        }

        pub inline fn read_raw(register: anytype) Word(@TypeOf(register)) {
            return Backend.read(register);
        }

        pub inline fn write(register: anytype, value: Value(@TypeOf(register))) void {
            write_raw(register, @bitCast(value));
        }

        pub inline fn write_raw(register: anytype, value: Word(@TypeOf(register))) void {
            Backend.write(register, value);
        }

        pub inline fn modify(register: anytype, fields: anytype) void {
            var value = read(register);
            inline for (@typeInfo(@TypeOf(fields)).@"struct".field_names) |name| {
                @field(value, name) = @field(fields, name);
            }
            write(register, value);
        }

        pub inline fn modify_one(register: anytype, comptime name: []const u8, value: @FieldType(Value(@TypeOf(register)), name)) void {
            var state = read(register);
            @field(state, name) = value;
            write(register, state);
        }

        pub inline fn alias(register: anytype, action: hal.RegisterAlias, bits: u32) void {
            const window: *volatile mz.mmio.Mmio(u32) = @ptrFromInt(@intFromPtr(register) + @backingInt(action));
            write(window, bits);
        }

        pub inline fn alias_bits(register: anytype, action: hal.RegisterAlias, comptime names: []const []const u8) void {
            alias(register, action, hal.field_mask(register, names));
        }

        pub const foreground = Backend.foreground;
        pub const dsb = Backend.dsb;
        pub const isb = Backend.isb;
        pub const wfi = Backend.wfi;

        pub const CriticalSection = struct {
            enable_on_leave: bool,

            pub fn leave(self: CriticalSection) void {
                if (self.enable_on_leave) Backend.unmask();
            }
        };

        pub inline fn mask() CriticalSection {
            const was_enabled = Backend.interrupts_enabled();
            Backend.mask();
            return .{ .enable_on_leave = was_enabled };
        }

        fn bank(comptime line: mz.cpu.Interrupt) usize {
            return @backingInt(line) / 32;
        }

        fn bit(comptime line: mz.cpu.Interrupt) u32 {
            return 1 << (@backingInt(line) % 32);
        }

        pub inline fn enabled(comptime line: mz.cpu.Interrupt) bool {
            return read(&core.nvic.ISER[bank(line)]) & bit(line) != 0;
        }

        pub inline fn enable(comptime line: mz.cpu.Interrupt) void {
            write(&core.nvic.ISER[bank(line)], bit(line));
        }

        pub inline fn disable(comptime line: mz.cpu.Interrupt) void {
            write(&core.nvic.ICER[bank(line)], bit(line));
        }

        pub inline fn clear_pending(comptime line: mz.cpu.Interrupt) void {
            write(&core.nvic.ICPR[bank(line)], bit(line));
        }
    };
}

const Volatile = struct {
    inline fn read(register: anytype) Word(@TypeOf(register)) {
        return if (@typeInfo(@typeInfo(@TypeOf(register)).pointer.child) == .int)
            register.*
        else
            @bitCast(register.read());
    }

    inline fn write(register: anytype, value: anytype) void {
        if (@typeInfo(@typeInfo(@TypeOf(register)).pointer.child) == .int)
            register.* = value
        else
            register.write_raw(value);
    }

    inline fn dsb() void {
        asm volatile ("dsb" ::: .{ .memory = true });
    }

    inline fn isb() void {
        asm volatile ("isb" ::: .{ .memory = true });
    }

    inline fn wfi() void {
        asm volatile ("wfi" ::: .{ .memory = true });
    }

    const interrupts_enabled = mz.cpu.interrupt.globally_enabled;
    const mask = mz.cpu.interrupt.disable_interrupts;
    const unmask = mz.cpu.interrupt.enable_interrupts;

    fn foreground() bool {
        var ipsr: u32 = undefined;
        var primask: u32 = undefined;
        var faultmask: u32 = undefined;
        var basepri: u32 = undefined;
        asm volatile (
            \\mrs %[ipsr], ipsr
            \\mrs %[primask], primask
            \\mrs %[faultmask], faultmask
            \\mrs %[basepri], basepri
            : [ipsr] "=r" (ipsr),
              [primask] "=r" (primask),
              [faultmask] "=r" (faultmask),
              [basepri] "=r" (basepri),
            :
            : .{ .memory = true });
        return rules.foreground(ipsr, primask, faultmask, basepri);
    }
};

pub inline fn dmb() void {
    if (comptime @hasDecl(mz, "power_bus")) {
        mz.power_bus.dmb();
    } else {
        asm volatile ("dmb" ::: .{ .memory = true });
    }
}
