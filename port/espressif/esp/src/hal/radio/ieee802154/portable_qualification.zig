//! Where the driver offers timed TX and receive windows. Its budgets are CPU
//! work, measured at one CPU clock per chip in one build mode
//! (docs/design/esp-openthread.md proposal 6, "Qualified CPU clock and build").
const std = @import("std");
const builtin = @import("builtin");
const Radio = if (builtin.is_test)
    @import("drivers").base.IEEE802154_Radio
else
    @import("microzig").drivers.base.IEEE802154_Radio;

/// What an image fixes at build time.
pub const Image = struct {
    is_h2: bool,
    mode: @TypeOf(builtin.mode),
    /// The C6 shares its radio with Wi-Fi or BLE, the H2 with BLE.
    coexistence: bool,
    /// It shares it with both at once.
    triple: bool = false,
    /// The image keeps the first-fault record, whose bookkeeping runs in
    /// every service.
    fault_record: bool = false,
    /// The root declares `esp_ieee802154_launch_bench`, to measure the budgets.
    launch_bench: bool = false,

    /// Whether the budgets can hold in this image at all.
    pub fn qualified(image: Image) bool {
        const shared_too_far = image.triple or (image.is_h2 and image.coexistence);
        return image.mode == .small and ((!image.fault_record and !shared_too_far) or image.launch_bench);
    }

    /// Whether they hold at this CPU clock. Null is a clock that cannot be read.
    pub fn offered(image: Image, cpu_hz: ?u32) bool {
        const hz = cpu_hz orelse return false;
        return image.qualified() and if (image.is_h2)
            hz == 96_000_000
        else if (image.coexistence)
            hz == 160_000_000
        else
            hz >= 80_000_000;
    }
};

/// `table` without the calls that need timed operations.
pub fn untimed(comptime table: Radio.VTable) Radio.VTable {
    var result = table;
    result.receive_at = null;
    result.set_csl = null;
    result.set_csl_sample_time = null;
    result.tx_at_lateness_us = null;
    result.tx_at_lead_us = null;
    return result;
}

const expect = std.testing.expect;
const c6: Image = .{ .is_h2 = false, .mode = .small, .coexistence = false };
const h2: Image = .{ .is_h2 = true, .mode = .small, .coexistence = false };

test "timed operations are offered only at the qualified CPU clock" {
    // Every CPU clock that the HAL's clock configurations accept.
    for ([_]u32{ 1_250_000, 2_500_000, 5_000_000, 10_000_000, 20_000_000, 40_000_000 }) |hz|
        try expect(!c6.offered(hz));
    for ([_]u32{ 80_000_000, 120_000_000, 160_000_000 }) |hz| try expect(c6.offered(hz));
    for ([_]u32{ 8_000_000, 16_000_000, 32_000_000, 48_000_000, 64_000_000 }) |hz| try expect(!h2.offered(hz));
    try expect(h2.offered(96_000_000));
    for ([_]Image{ c6, h2 }) |image| try expect(!image.offered(null));
}

test "timed operations are offered only in a ReleaseSmall HAL" {
    for ([_]Image{ c6, h2 }) |image| for (std.enums.values(@TypeOf(builtin.mode))) |mode| {
        var built = image;
        built.mode = mode;
        try std.testing.expectEqual(mode == .small, built.offered(96_000_000));
    };
}

test "C6 coexistence requires 160 MHz and the bench exempts the fault record" {
    for ([_]bool{ false, true }) |coexistence| {
        for ([_]bool{ false, true }) |recording| {
            for ([_]bool{ false, true }) |bench| {
                var image = c6;
                image.coexistence = coexistence;
                image.fault_record = recording;
                image.launch_bench = bench;
                for ([_]u32{ 80_000_000, 120_000_000, 160_000_000 }) |hz| {
                    const offered = (!coexistence or hz == 160_000_000) and (!recording or bench);
                    try std.testing.expectEqual(offered, image.offered(hz));
                }
                try expect(!image.offered(null));
                image.mode = .debug;
                try expect(!image.offered(160_000_000));
            }
        }
    }
    var recorded = h2;
    recorded.fault_record = true;
    try expect(!recorded.offered(96_000_000));
    recorded.launch_bench = true;
    try expect(recorded.offered(96_000_000));
}

test "an H2 shared with BLE offers timed operations only to the launch bench" {
    var image = h2;
    image.coexistence = true;
    try expect(!image.offered(96_000_000));
    image.launch_bench = true;
    try expect(image.offered(96_000_000));
}

test "an image with all three radios offers timed operations only to the launch bench" {
    var image = c6;
    image.coexistence = true;
    image.triple = true;
    try expect(!image.offered(160_000_000));
    image.launch_bench = true;
    try expect(image.offered(160_000_000));
    try expect(!image.offered(120_000_000));
}

test "the untimed vtable lacks the timed calls and keeps the rest" {
    const Calls = struct {
        fn receive_at(_: *anyopaque, _: u8, _: u64, _: u32) Radio.Error!void {}
        fn raise_frame_counter(_: *anyopaque, _: u32) void {}
    };
    // Only the calls named here are looked at.
    const stripped = comptime blk: {
        var table: Radio.VTable = undefined;
        table.receive_at = Calls.receive_at;
        table.raise_frame_counter = Calls.raise_frame_counter;
        break :blk untimed(table);
    };
    try expect(stripped.receive_at == null and stripped.set_csl == null);
    try expect(stripped.set_csl_sample_time == null and stripped.tx_at_lateness_us == null);
    try expect(stripped.tx_at_lead_us == null);
    try expect(stripped.raise_frame_counter != null);
}
