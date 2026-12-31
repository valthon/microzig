const std = @import("std");
const expect = std.testing.expect;

test "only the two reporting vectors indicate recursion, whatever the mode bits" {
    for ([_]usize{ 1, 3 }) |mode| {
        try expect(!nested(0x100 | mode, 0x200, 0x300));
        try expect(nested(0x200 | mode, 0x200, 0x300));
        try expect(nested(0x300 | mode, 0x200, 0x300));
        // A CLIC exception entry is aligned to 64 bytes only.
        try expect(!nested(0x240 | mode, 0x200, 0x300));
    }
}

test "panic, trap and final trap advance the vector" {
    try expect(vector(.panic, 1, 2, 3) == 1);
    try expect(vector(.trap, 1, 2, 3) == 2);
    try expect(vector(.last_resort, 1, 2, 3) == 3);
}

test "halt never arms or requests reset" {
    try expect(restarts(.restart));
    try expect(!restarts(.halt));
}

test "panic uses the console if logging is absent or silent" {
    try expect(fallback(false, false));
    try expect(fallback(true, true));
    try expect(!fallback(true, false));
}

test "one byte every 40 ms cannot renew the report budget" {
    var budget: Budget = .{};
    var delays: usize = 0;
    for (0..2048) |_| {
        for (0..400) |_| {
            if (!budget.take()) break;
            delays += 1;
        }
    }
    try expect(delays * 100 == 1_000_000);
    try expect(budget.remaining == 0);
    try expect(!budget.take());
}

test "stack words fit entirely within RAM" {
    try expect(words(100, 100, 500) == 64);
    try expect(words(496, 100, 500) == 1);
    for ([_]usize{ 96, 101, 500, 0xfffffffc }) |sp| try expect(words(sp, 100, 500) == 0);
}

pub const Action = enum { restart, halt };
pub const Stage = enum { panic, trap, last_resort };

/// C6 TRM v1.2 register 1.9: mtvec drops the low 8 bits of the base address. H2 and C3 are
/// alike (ESP-IDF v6.1.1 riscv/vectors_intc.S). The CLIC cores drop 6 (riscv/vectors_clic.S).
pub const vector_alignment = 256;

/// mtvec reads back with its mode in the low bits: 1 (C6 TRM v1.2 register 1.9), or 3 on a CLIC
/// core (P4 TRM v1.0 section 2.9.2.1).
pub inline fn nested(current: usize, entry: usize, last: usize) bool {
    const base = current & ~@as(usize, 63);
    return base == entry or base == last;
}

pub inline fn vector(comptime stage: Stage, entry: anytype, last: @TypeOf(entry), stopped: @TypeOf(entry)) @TypeOf(entry) {
    return switch (stage) {
        .panic => entry,
        .trap => last,
        .last_resort => stopped,
    };
}

pub fn restarts(action: Action) bool {
    return action == .restart;
}

pub fn fallback(logs: bool, silent: bool) bool {
    return !logs or silent;
}

pub const Budget = struct {
    remaining: u16 = 10_000,

    /// Reserve one 100 us delay, across all bytes of this output.
    pub inline fn take(self: *Budget) bool {
        if (self.remaining == 0) return false;
        self.remaining -%= 1;
        return true;
    }
};

pub inline fn words(sp: usize, low: usize, high: usize) usize {
    if (sp < low or sp >= high or sp & 3 != 0) return 0;
    return @min(64, (high -% sp) / 4);
}

test "watchdog holds five nominal seconds after stage-zero scaling" {
    try expect(watchdog_hold(false, 0, 0) == 340000);
    try expect(watchdog_hold(false, 2, 3) == 10240);
    try expect(watchdog_hold(true, 2, 1) == 85449);
}

// IDF v6.1.1 soc/<chip>/include/soc/clk_tree_defs.h and
// esp_hal_wdt/<chip>/include/hal/{lpwdt,rwdt}_ll.h, stage zero.
pub inline fn watchdog_hold(comptime c3: bool, source: u3, delay: u2) u32 {
    const ticks: u32 = if (source == 0) 5 * 136_000 else if (c3 and source == 2) 5 * 17_500_000 / 256 else 5 * 32_768;
    return ticks >> (1 +% @as(u5, delay));
}
