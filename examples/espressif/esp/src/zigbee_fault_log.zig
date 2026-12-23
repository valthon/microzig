//! Logs the ESP 802.15.4 driver's first-fault record beside each Zigbee radio
//! fault (docs/design/esp-ieee802154.md, First-fault record). The Zigbee
//! adapter holds only the type-erased radio, so the images that own the
//! concrete one hand the record over here.
const std = @import("std");

/// `device`'s radio interface, with a poll that logs the driver's record as it
/// hands a `.fault` over. The image must opt in to the record with root decl
/// `esp_ieee802154_fault_record`; without it `take` does not exist and the
/// build fails.
pub fn logged_radio(comptime Device: type, comptime device: *Device) @TypeOf(device.ieee802154_radio()) {
    const Log = struct {
        /// Poll of `.fault` has just closed the batch, and the adapter enables
        /// again only after poll returns.
        fn record(ptr: *anyopaque) void {
            const taken = Device.fault_record.take(@ptrCast(@alignCast(ptr)));
            if (taken.record) |held|
                std.log.warn("Zigbee radio fault_record lost={d} {f}", .{ taken.lost, held })
            else
                std.log.warn("Zigbee radio fault_record held=none lost={d}", .{taken.lost});
        }
    };
    return comptime report_faults_on_poll(@TypeOf(device.ieee802154_radio()), device.ieee802154_radio(), Log.record);
}

/// `base` with a poll that runs `report` on the concrete radio after it
/// dequeues a `.fault` and before it returns the event. Every other entry
/// is `base`'s own.
fn report_faults_on_poll(comptime Interface: type, comptime base: Interface, comptime report: fn (*anyopaque) void) Interface {
    const Wrapped = struct {
        const vtable = table: {
            var table = base.vtable.*;
            table.poll = poll;
            break :table table;
        };

        fn poll(ptr: *anyopaque, mode: Interface.PollMode) ?Interface.Event {
            const event = base.vtable.poll(ptr, mode) orelse return null;
            if (event == .fault) report(ptr);
            return event;
        }
    };
    return .{ .ptr = base.ptr, .vtable = &Wrapped.vtable };
}

test "a polled fault runs the report before poll returns it, and nothing else changes" {
    const Fake = struct {
        const PollMode = enum { drain, preserve_fault };
        const Event = union(enum) { fault: u32, rx: void };
        const VTable = struct {
            poll: *const fn (*anyopaque, PollMode) ?Event,
            enable: *const fn (*anyopaque) void,
        };

        ptr: *anyopaque,
        vtable: *const VTable,

        var device: u8 = 0;
        var queue = [_]?Event{ .{ .rx = {} }, .{ .fault = 2 }, null };
        var polled: usize = 0;
        var modes: [3]?PollMode = @splat(null);
        /// How many events poll had dequeued when each report ran.
        var reports: [2]?usize = @splat(null);
        var report_count: usize = 0;

        fn poll(ptr: *anyopaque, mode: PollMode) ?Event {
            std.debug.assert(ptr == @as(*anyopaque, &device));
            modes[polled] = mode;
            defer polled += 1;
            return queue[polled];
        }

        fn enable(_: *anyopaque) void {}

        fn report(ptr: *anyopaque) void {
            std.debug.assert(ptr == @as(*anyopaque, &device));
            reports[report_count] = polled;
            report_count += 1;
        }

        const base: @This() = .{ .ptr = &device, .vtable = &.{ .poll = poll, .enable = enable } };
    };
    const radio = report_faults_on_poll(Fake, Fake.base, Fake.report);
    try std.testing.expectEqual(Fake.base.ptr, radio.ptr);
    try std.testing.expectEqual(Fake.base.vtable.enable, radio.vtable.enable);
    try std.testing.expectEqual(Fake.Event{ .rx = {} }, radio.vtable.poll(radio.ptr, .drain).?);
    try std.testing.expectEqual(@as(usize, 0), Fake.report_count);
    try std.testing.expectEqual(Fake.Event{ .fault = 2 }, radio.vtable.poll(radio.ptr, .preserve_fault).?);
    try std.testing.expectEqual(@as(usize, 1), Fake.report_count);
    // The report ran after poll dequeued the fault, before poll returned it.
    try std.testing.expectEqual(@as(?usize, 2), Fake.reports[0]);
    try std.testing.expectEqual(null, radio.vtable.poll(radio.ptr, .drain));
    try std.testing.expectEqual(@as(usize, 1), Fake.report_count);
    try std.testing.expectEqualSlices(?Fake.PollMode, &.{ .drain, .preserve_fault, .drain }, &Fake.modes);
}
