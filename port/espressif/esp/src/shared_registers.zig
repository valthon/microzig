//! Shared-register updates on the ESP high-performance core.
pub inline fn update(word: anytype, clear_mask: @TypeOf(word.read()), set_mask: @TypeOf(word.read())) void {
    word.write((word.read() & ~clear_mask) | set_mask);
}

pub const VolatileWord = struct {
    ptr: *volatile u32,

    pub inline fn read(self: VolatileWord) u32 {
        return self.ptr.*;
    }

    pub inline fn write(self: VolatileWord, value: u32) void {
        self.ptr.* = value;
    }
};

pub fn Pair(comptime Low: type, comptime High: type) type {
    return struct {
        low: Low,
        high: High,

        pub inline fn read(self: @This()) u64 {
            return @as(u64, self.low.read()) | (@as(u64, self.high.read()) << 32);
        }

        pub inline fn write(self: @This(), value: u64) void {
            self.low.write(@truncate(value));
            self.high.write(@truncate(value >> 32));
        }
    };
}

pub inline fn pair(low: anytype, high: anytype) Pair(MmioWord(@TypeOf(low)), MmioWord(@TypeOf(high))) {
    return .{ .low = .{ .register = low }, .high = .{ .register = high } };
}

fn register_value(comptime Register: type) type {
    const read = @typeInfo(Register).pointer.child.read;
    return @typeInfo(@TypeOf(read)).@"fn".return_type.?;
}

fn MmioWord(comptime Register: type) type {
    const Value = register_value(Register);
    const Int = @Int(.unsigned, @bitSizeOf(Value));
    return struct {
        register: Register,

        pub inline fn read(self: @This()) Int {
            return @bitCast(self.register.read());
        }

        pub inline fn write(self: @This(), value: Int) void {
            self.register.write_raw(value);
        }
    };
}

/// Use inside a section already covering the operation.
pub inline fn modify(register: anytype, fields: anytype) void {
    const Value = register_value(@TypeOf(register));
    const Int = @Int(.unsigned, @bitSizeOf(Value));
    var values: Value = @bitCast(@as(Int, 0));
    var mask: Int = 0;
    inline for (@typeInfo(@TypeOf(fields)).@"struct".field_names) |name| {
        @field(values, name) = @field(fields, name);
        const FieldBits = @Int(.unsigned, @bitSizeOf(@FieldType(Value, name)));
        mask |= @as(Int, ~@as(FieldBits, 0)) << @bitOffsetOf(Value, name);
    }
    update(MmioWord(@TypeOf(register)){ .register = register }, mask, @bitCast(values));
}

pub inline fn guarded_modify(comptime interrupt: type, register: anytype, fields: anytype) void {
    const cs = interrupt.enter_critical_section();
    defer cs.leave();
    modify(register, fields);
}

pub inline fn guarded_update(comptime interrupt: type, word: anytype, clear_mask: @TypeOf(word.read()), set_mask: @TypeOf(word.read())) void {
    const cs = interrupt.enter_critical_section();
    defer cs.leave();
    update(word, clear_mask, set_mask);
}

pub inline fn clear_pending(comptime interrupt: type, word: anytype, bits: u32) void {
    const cs = interrupt.enter_critical_section();
    defer cs.leave();
    word.write(bits);
    word.write(0);
}

pub inline fn reset_pulse(comptime interrupt: type, word: anytype, bits: @TypeOf(word.read())) void {
    const cs = interrupt.enter_critical_section();
    defer cs.leave();
    update(word, 0, bits);
    update(word, bits, 0);
}

/// The caller holds a section from unlock through the deferred lock.
fn WriteProtection(comptime Register: type) type {
    return struct {
        register: Register,

        pub inline fn lock(self: @This()) void {
            self.register.write_raw(0);
        }
    };
}

pub inline fn unlock(register: anytype, key: u32) WriteProtection(@TypeOf(register)) {
    register.write_raw(key);
    return .{ .register = register };
}

// Runtime MWDT disable is one protected transaction, including its update strobe.
pub inline fn disable_main_watchdog(comptime interrupt: type, regs: anytype, key: u32) void {
    const cs = interrupt.enter_critical_section();
    defer cs.leave();
    const protection = unlock(&regs.WDTWPROTECT, key);
    defer protection.lock();
    modify(&regs.WDTCONFIG0, .{ .WDT_EN = 0, .WDT_FLASHBOOT_MOD_EN = 0 });
    modify(&regs.WDTCONFIG0, .{ .WDT_CONF_UPDATE_EN = 1 });
}
