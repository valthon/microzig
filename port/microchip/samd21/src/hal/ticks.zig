//! Pure ARMv6-M SysTick arithmetic (ARM DDI 0419E B3.3.1).
pub fn Counter(comptime mhz: u32) type {
    return struct {
        pub const period: u24 = @intCast(mhz << 18);
        pub const span = (@as(u64, 1) << 32) * period;

        epoch: u32,
        elapsed: u24,

        pub fn sample(epoch: u32, counter: u24, pending: bool) @This() {
            return .{
                .epoch = epoch +% @intFromBool(pending),
                .elapsed = if (counter == 0) 0 else period - counter,
            };
        }

        pub fn cycles(value: @This()) u64 {
            return @as(u64, value.epoch) * period + value.elapsed;
        }

        pub fn us(value: @This()) u64 {
            return (@as(u64, value.epoch) << 18) + value.elapsed / mhz;
        }
    };
}

pub fn delay_cycles(us: u32, max_hz: u32) u64 {
    return (@as(u64, us) * max_hz + 999_999) / 1_000_000;
}

test "SysTick counter zero and pending wrap at both rates" {
    const expect = @import("std").testing.expectEqual;
    inline for (.{ 8, 48 }) |mhz| {
        const C = Counter(mhz);
        try expect(0, C.sample(0, 0, false).cycles());
        try expect(1, C.sample(0, C.period - 1, false).cycles());
        try expect(C.period - 1, C.sample(0, 1, false).cycles());
        try expect(C.period, C.sample(0, 0, true).cycles());
        try expect(C.period, C.sample(1, 0, false).cycles());
        try expect(C.period + 1, C.sample(0, C.period - 1, true).cycles());
        try expect((1 << 18) + 1, C.sample(1, C.period - mhz, false).us());
        try expect(C.span - 1, C.sample(0xffff_ffff, 1, false).cycles());
        try expect(0, C.sample(0xffff_ffff, 0, true).cycles());
    }
}

test "delays round up using the fastest clock" {
    const expect = @import("std").testing.expectEqual;
    try expect(9, delay_cycles(1, 8_160_000));
    try expect(204, delay_cycles(25, 8_160_000));
    try expect(49, delay_cycles(1, 49_000_000));
}
