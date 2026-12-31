//! How the key-value store reset self-test on the XIAO nRF52840 Sense gets back from every hang.
//!
//! One watchdog runs from the root init hook of every boot, before the HAL starts, always with
//! `timeout_ticks`: once it runs, nothing stops or reconfigures it (nRF52840 PS v1.11 §6.36.3). The
//! image reloads it only through `Guard.poll`, while the time advances and the boot has time left. A
//! hang with interrupts masked, a lost clock and a loop that only polls all end in its reset.
//!
//! The planned cuts use the same watchdog. `Guard.cut` reloads it for the last time, waits until the
//! delay of the cut is left and only then plans the reset: it writes the retained record and the word
//! that makes the bootloader start the application at once. A hang before that is not planned.
//!
//! The image asks the Adafruit bootloader for its single-tap mode (Adafruit_nRF52_Bootloader 0.11.0
//! src/main.c, APP_ASKS_FOR_SINGLE_TAP_RESET): after any reset the bootloader stays in UF2 mode,
//! unless the start word reads DFU_DBL_RESET_APP. The image writes that word only for a planned reset
//! and the bootloader clears it before it starts an application, so no code of the image has to run
//! after an unplanned reset. RAM that lost its contents (§5.3.6.8 does not promise them) counts as
//! unplanned too. Without a USB host the bootloader starts the application after 3 s, which then
//! idles.
//!
//! The bootloader keeps running with the watchdog on: its loop services all eight reload registers
//! when the watchdog runs (lib/sdk11/components/libraries/bootloader_dfu/bootloader.c,
//! wait_for_events), and a soft reset leaves the watchdog running (§5.3.6.8). A watchdog reset stops it.
//!
//! What a boot does. The first row that fits applies.
//!
//! | Watchdog | Reset | Record | Next |
//! |---|---|---|---|
//! | runs, of another program, 60 s or less | any | any | `expire`: plan its reset and wait for it |
//! | runs, of another program, longer | any | any | `bootloader` |
//! | runs, ours | any | any | `idle` |
//! | stopped | not the watchdog | any | `idle` |
//! | stopped | watchdog | cut or cut_failed, 1 to `max_cuts` | `verify` the cut |
//! | stopped | watchdog | cut or cut_failed, another count | `bootloader` |
//! | stopped | watchdog | leave | `bootloader`, now without a watchdog |
//! | stopped | watchdog | expire, running, hang or unreadable | `idle` |
//!
//! `idle` never writes to flash. It takes commands and returns to the bootloader when none comes.
//! So flash is written only after a command, by the boots of at most `max_cuts` cuts in a row, and
//! every other loop of resets passes through the bootloader.
//!
//! Not covered: the start-up code between the bootloader's jump and the start of the watchdog, which
//! sets up the RAM and takes the decision above, a hang of the bootloader after a watchdog reset,
//! which has stopped the watchdog, and a damaged bootloader.
const std = @import("std");

/// Longer than anything the self-test does between two calls of `Guard.poll`. The longest is the
/// preparation of a trial, which erases up to ten sectors of the QSPI flash.
pub const timeout_ticks = 6 * 32768;
pub const timeout_us = 6_000_000;
/// The host has this long before a cut to take what it was sent.
const quiet_us = 20_000;
const reload_every_us = 250_000;
const longest_expiry_ticks = 60 * 32768;

/// Word of the application at offset 0x200 that asks for the single-tap mode, and the word in RAM that
/// skips it once (DFU_DBL_RESET_MEM and DFU_DBL_RESET_APP in src/main.c of the bootloader).
pub const single_tap_magic: u32 = 0x87eeb07c;
pub const start_word_address = 0x20007F7C;
pub const start_application: u32 = 0x4ee5677e;

/// What the image was about when the chip was reset. Fits the 16 bits of the board's breadcrumb.
pub const Record = packed struct(u16) {
    kind: Kind = .unreadable,
    /// The cuts since the run began, with this one.
    cuts: u8 = 0,

    pub const Kind = enum(u8) {
        unreadable,
        running,
        /// A cut of the test.
        cut,
        /// A cut whose flash operation returned an error first.
        cut_failed,
        /// Waits for the watchdog of the program before.
        expire,
        /// Waits for the watchdog, for a bootloader without one.
        leave,
        /// The proof that a hang ends in the bootloader.
        hang,
    };

    /// `breadcrumb` is the retained word, `magic` its upper half.
    pub fn decode(breadcrumb: u32, magic: u32) Record {
        if (breadcrumb & 0xffff_0000 != magic) return .{};
        const kind = std.enums.fromInt(Kind, @as(u8, @truncate(breadcrumb))) orelse return .{};
        return .{ .kind = kind, .cuts = @truncate(breadcrumb >> 8) };
    }
};

pub const Watchdog = union(enum) {
    stopped,
    ours,
    /// Its timeout in ticks.
    foreign: u33,
};

pub const Next = union(enum) {
    idle,
    verify: struct { io_failed: bool },
    expire,
    bootloader,
};

pub fn decide(watchdog: Watchdog, watchdog_reset: bool, record: Record, max_cuts: u8) Next {
    switch (watchdog) {
        .foreign => |ticks| return if (ticks <= longest_expiry_ticks) .expire else .bootloader,
        .ours => return .idle,
        .stopped => {},
    }
    if (!watchdog_reset) return .idle;
    return switch (record.kind) {
        .cut, .cut_failed => if (record.cuts == 0 or record.cuts > max_cuts)
            .bootloader
        else
            .{ .verify = .{ .io_failed = record.kind == .cut_failed } },
        .leave => .bootloader,
        .unreadable, .running, .expire, .hang => .idle,
    };
}

/// `Port` has `now_us() u64`, `reload() void`, `service() void` (USB) and `plan(Record) void`.
pub fn Guard(comptime Port: type) type {
    return struct {
        const Self = @This();

        reloaded_us: u64 = 0,
        deadline_us: u64 = 0,
        /// The reset is wanted: nothing reloads the watchdog any more.
        expiring: bool = false,

        /// Gives the program `for_us` from now on.
        pub fn allow(self: *Self, for_us: u64) void {
            self.deadline_us = Port.now_us() + for_us;
        }

        pub fn poll(self: *Self) void {
            self.poll_at(Port.now_us());
        }

        pub fn poll_at(self: *Self, now_us: u64) void {
            if (self.expiring or now_us >= self.deadline_us or now_us -| self.reloaded_us < reload_every_us) return;
            self.reloaded_us = now_us;
            Port.reload();
        }

        /// Returns `delay_us` before the watchdog resets the chip, with the reset planned as `record`.
        /// The clock and the watchdog count the same oscillator (nRF52840 PS v1.11 §§6.22 and 6.36).
        pub fn cut(self: *Self, delay_us: u32, record: Record) void {
            self.expiring = true;
            Port.reload();
            const start = Port.now_us();
            const wait = timeout_us - @as(u64, delay_us);
            while (Port.now_us() - start < wait - quiet_us) Port.service();
            while (Port.now_us() - start < wait) {}
            Port.plan(record);
        }

        /// The planned reset did not come.
        pub fn missed(self: *Self) void {
            Port.plan(.{ .kind = .running });
            self.expiring = false;
        }
    };
}

const test_magic: u32 = 0xB12D_0000;

fn decoded(word: u32) Record {
    return .decode(word, test_magic);
}

test "a record survives in the breadcrumb and anything else is unreadable" {
    const record: Record = .{ .kind = .cut, .cuts = 24 };
    try std.testing.expectEqual(record, decoded(test_magic | @as(u16, @bitCast(record))));
    try std.testing.expectEqual(Record.Kind.unreadable, decoded(@as(u16, @bitCast(record))).kind);
    try std.testing.expectEqual(Record.Kind.unreadable, decoded(test_magic | 0xff).kind);
    try std.testing.expectEqual(Record.Kind.unreadable, decoded(0xffff_ffff).kind);
}

test "only a watchdog reset with a planned cut resumes the test" {
    for (std.enums.values(Record.Kind)) |kind| for ([_]bool{ false, true }) |dog| {
        const next = decide(.stopped, dog, .{ .kind = kind, .cuts = 3 }, 24);
        const planned = dog and (kind == .cut or kind == .cut_failed);
        try std.testing.expectEqual(planned, next == .verify);
        if (planned) try std.testing.expectEqual(kind == .cut_failed, next.verify.io_failed);
        try std.testing.expectEqual(dog and kind == .leave, next == .bootloader);
    };
}

test "the cuts in a row have a bound" {
    for ([_]Record.Kind{ .cut, .cut_failed }) |kind| {
        try std.testing.expect(decide(.stopped, true, .{ .kind = kind, .cuts = 1 }, 24) == .verify);
        try std.testing.expect(decide(.stopped, true, .{ .kind = kind, .cuts = 24 }, 24) == .verify);
        try std.testing.expect(decide(.stopped, true, .{ .kind = kind, .cuts = 25 }, 24) == .bootloader);
        try std.testing.expect(decide(.stopped, true, .{ .kind = kind, .cuts = 0 }, 24) == .bootloader);
    }
}

test "a watchdog that already runs is adopted, expired or left to the bootloader" {
    for (std.enums.values(Record.Kind)) |kind| for ([_]bool{ false, true }) |dog| {
        const record: Record = .{ .kind = kind, .cuts = 3 };
        try std.testing.expect(decide(.ours, dog, record, 24) == .idle);
        try std.testing.expect(decide(.{ .foreign = 20 * 32768 }, dog, record, 24) == .expire);
        try std.testing.expect(decide(.{ .foreign = longest_expiry_ticks + 1 }, dog, record, 24) == .bootloader);
    };
}

/// The chip as the guard sees it. The watchdog counts on whatever the program does.
const TestPort = struct {
    var time_us: u64 = 0;
    /// What the program sees of the time can stop, that of the watchdog cannot.
    var clock_stopped_us: ?u64 = null;
    var reloaded_us: u64 = 0;
    var serviced_us: u64 = 0;
    var planned: Record = .{ .kind = .running };
    var planned_us: u64 = 0;

    fn start() void {
        time_us = 0;
        clock_stopped_us = null;
        reloaded_us = 0;
        serviced_us = 0;
        planned = .{ .kind = .running };
        planned_us = 0;
    }

    fn now_us() u64 {
        time_us += 7;
        return clock_stopped_us orelse time_us;
    }
    fn reload() void {
        reloaded_us = time_us;
    }
    fn service() void {
        time_us += 40;
        serviced_us = time_us;
    }
    fn plan(record: Record) void {
        planned = record;
        planned_us = time_us;
    }
    fn expires_us() u64 {
        return reloaded_us + timeout_us;
    }
};
const TestGuard = Guard(TestPort);

test "polling keeps the watchdog fed until the time of the boot is over" {
    TestPort.start();
    var guard: TestGuard = .{};
    guard.allow(120_000_000);
    while (TestPort.time_us < 200_000_000 and TestPort.time_us < TestPort.expires_us()) {
        TestPort.time_us += 5_000;
        guard.poll();
    }
    try std.testing.expect(TestPort.time_us >= 120_000_000);
    try std.testing.expect(TestPort.time_us <= 120_000_000 + timeout_us + 10_000);
}

test "a stopped clock stops the reloads" {
    TestPort.start();
    var guard: TestGuard = .{};
    guard.allow(120_000_000);
    TestPort.time_us = 1_000_000;
    guard.poll();
    TestPort.clock_stopped_us = TestPort.time_us;
    while (TestPort.time_us < TestPort.expires_us()) {
        TestPort.time_us += 5_000;
        guard.poll();
    }
    try std.testing.expect(TestPort.time_us < 8_000_000);
}

test "a cut is planned only when its delay is left, and nothing reloads after it" {
    for ([_]u32{ 500, 3_000, 16_000 }) |delay| {
        TestPort.start();
        var guard: TestGuard = .{};
        guard.allow(120_000_000);
        TestPort.time_us = 3_000_000;
        guard.poll();
        guard.cut(delay, .{ .kind = .cut, .cuts = 1 });
        try std.testing.expectEqual(Record.Kind.cut, TestPort.planned.kind);
        const left = TestPort.expires_us() - TestPort.planned_us;
        try std.testing.expect(left <= delay and left > delay - 50);
        try std.testing.expect(TestPort.planned_us - TestPort.serviced_us >= quiet_us - 100);
        const reloaded = TestPort.reloaded_us;
        TestPort.time_us += 400_000;
        guard.poll();
        try std.testing.expectEqual(reloaded, TestPort.reloaded_us);
        guard.missed();
        try std.testing.expectEqual(Record.Kind.running, TestPort.planned.kind);
        guard.poll();
        try std.testing.expect(TestPort.reloaded_us != reloaded);
    }
}
