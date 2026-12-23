//! Host test root for the S31 I2C, SPI and TWAI contracts, which reuse sibling
//! HAL logic files outside their own directories.
test {
    _ = @import("i2c/s31.zig");
    _ = @import("spi/s31.zig");
    _ = @import("twai/s31.zig");
}

const std = @import("std");
const i2c = @import("i2c/s31.zig");
const spi = @import("spi/s31.zig");

test "SSD1306 and SH1106 portable writev command shapes" {
    // Both displays use 0x00 for the I2C command control byte and an
    // empty preamble in SPI mode. Exercise an argument-less command
    // on both buses and a command with an argument in SPI mode.
    const cases = [_]struct { cmd: u8, with_arg: u8, arg: u8 }{
        .{ .cmd = 0xaf, .with_arg = 0x8d, .arg = 0x14 },
        .{ .cmd = 0xae, .with_arg = 0x81, .arg = 0x80 },
    };
    for (cases) |display| {
        const i2c_chunks = [_][]const u8{ &.{0}, &.{display.cmd}, &.{} };
        const i2c_length = try i2c.admitted_total(&i2c_chunks);
        var i2c_machine: i2c.Machine = .{};
        try i2c_machine.claim();
        _ = try i2c_machine.start(0x3c, i2c_length, 0);
        var i2c_cursor: i2c.VectorCursor([]const u8, i2c.fifo_bytes) = .{};
        var tx: [2]u8 = undefined;
        try std.testing.expectEqual(tx.len, i2c_machine.segment.write_len);
        try std.testing.expect(i2c_cursor.prepare(&i2c_chunks, i2c_machine.segment.write_len));
        i2c_cursor.copy(&tx);
        try std.testing.expectEqualSlices(u8, &.{ 0, display.cmd }, &tx);

        const spi_cases = [_]struct { chunks: [3][]const u8, expected: []const u8 }{
            .{ .chunks = .{ &.{}, &.{display.cmd}, &.{} }, .expected = &.{display.cmd} },
            .{ .chunks = .{ &.{}, &.{display.with_arg}, &.{display.arg} }, .expected = &.{ display.with_arg, display.arg } },
        };
        for (spi_cases) |shape| {
            const spi_length = try i2c.admitted_total(&shape.chunks);
            var spi_machine: spi.Machine = .{};
            try spi_machine.claim();
            _ = try spi_machine.start(spi_length, 0);
            var spi_cursor: i2c.VectorCursor([]const u8, spi.fifo_bytes) = .{};
            try std.testing.expectEqual(shape.expected.len, spi_machine.chunk);
            try std.testing.expect(spi_cursor.prepare(&shape.chunks, spi_machine.chunk));
            spi_cursor.copy(tx[0..spi_machine.chunk]);
            try std.testing.expectEqualSlices(u8, shape.expected, tx[0..spi_machine.chunk]);
        }
    }
}

test "sparse TX and RX preparation resumes across FIFO service steps" {
    try check_sparse_vectors(i2c.fifo_bytes);
    try check_sparse_vectors(spi.fifo_bytes);
}

fn check_sparse_vectors(comptime capacity: usize) !void {
    const gap = 2 * capacity;
    const tail = [_]u8{ 2, 3 };
    var source: [gap + 2][]const u8 = @splat(&.{});
    source[0] = &.{1};
    source[gap + 1] = &tail;
    var a: [1]u8 = .{0};
    var b: [2]u8 = .{ 0, 0 };
    var sink: [gap + 2][]u8 = @splat(a[0..0]);
    sink[0] = &a;
    sink[gap + 1] = &b;
    try std.testing.expectEqual(@as(usize, 3), try i2c.admitted_total(&source));
    try std.testing.expectEqual(@as(usize, 3), try i2c.admitted_total(&sink));
    var tx: i2c.VectorCursor([]const u8, capacity) = .{};
    var rx: i2c.VectorCursor([]u8, capacity) = .{};
    for (1..3) |step| {
        try std.testing.expect(!tx.prepare(&source, 2));
        try std.testing.expect(!rx.prepare(&sink, 2));
        try std.testing.expectEqual(step * capacity, tx.index);
        try std.testing.expectEqual(step * capacity, rx.index);
    }
    try std.testing.expect(tx.prepare(&source, 2));
    try std.testing.expect(rx.prepare(&sink, 2));
    var bytes: [2]u8 = undefined;
    tx.copy(&bytes);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2 }, &bytes);
    rx.copy(&bytes);
    try std.testing.expect(tx.prepare(&source, 1));
    tx.copy(bytes[0..1]);
    try std.testing.expect(rx.prepare(&sink, 1));
    rx.copy(bytes[0..1]);
    try std.testing.expectEqualSlices(u8, &.{1}, &a);
    try std.testing.expectEqualSlices(u8, &tail, &b);
}

test "checked vector totals reject wrapping in either direction" {
    // Stand in for descriptors with these lengths, without allocating
    // usize-sized backing buffers on the host.
    const Chunk = struct { len: usize };
    const fits = [_]Chunk{ .{ .len = std.math.maxInt(usize) }, .{ .len = 0 } };
    const wraps = [_]Chunk{ .{ .len = std.math.maxInt(usize) }, .{ .len = 1 } };
    try std.testing.expectEqual(std.math.maxInt(usize), try i2c.admitted_total(&fits));
    try std.testing.expectError(error.InvalidConfig, i2c.admitted_total(&wraps));
}

test "S31 I2C late timeout blocks a write continuation" {
    try expect_late_i2c_timeout(.write);
}

test "S31 I2C late timeout blocks a read continuation" {
    try expect_late_i2c_timeout(.read);
}

test "S31 I2C late timeout blocks a STOP-only continuation" {
    try expect_late_i2c_timeout(.stop_only);
}

fn expect_late_i2c_timeout(comptime kind: enum { write, read, stop_only }) !void {
    for ([_]u32{ i2c.events.time_out, i2c.events.scl_st_to, i2c.events.scl_main_st_to }) |timeout| {
        var machine: i2c.Machine = .{};
        try machine.claim();
        const total = i2c.chunk_bytes + 1;
        const generation = try machine.start(0x42, if (kind == .read) 0 else total, if (kind == .read) total else 0);
        if (kind == .stop_only) try machine.cancel();

        // Sample END while the bus is busy. While service prepares the
        // next list, hardware times out and returns the bus to idle.
        const recorded = i2c.events.end_detect;
        const boundary = machine.reconcile(i2c.Snapshot.decode(recorded, true, i2c.chunk_bytes, 0xff));
        try std.testing.expectEqual(if (kind == .stop_only) i2c.Action.send_stop else .load, boundary.action);
        try std.testing.expectEqual(kind == .stop_only, machine.segment.stop_only);
        try std.testing.expectEqual(@as(u8, if (kind == .read) 1 else 0), machine.segment.read_len);
        try std.testing.expectEqual(@as(u8, if (kind == .write) 1 else 0), machine.segment.write_len);

        // The W1C acknowledgement uses the old snapshot. The last read
        // sees the new error, and a subsequent service step owns recovery.
        const pending = (recorded | timeout) & ~recorded;
        var at_start = machine;
        try std.testing.expect(at_start.confirm_continuation(0));
        try std.testing.expect(!machine.confirm_continuation(pending));
        try std.testing.expect(!machine.segment_open);
        try std.testing.expect(!machine.stop_issued);
        try std.testing.expect(machine.poll() == null);
        const failure = machine.reconcile(i2c.Snapshot.decode(pending, false, 0, 0));
        try std.testing.expectEqual(i2c.Action.reset_fsm, failure.action);
        try std.testing.expect(machine.poll() == null);
        _ = machine.reconcile(i2c.Snapshot.decode(0, false, 0, 0));
        try std.testing.expectEqual(i2c.Completion{
            .generation = generation,
            .outcome = .timeout,
            .written = if (kind == .read) 0 else i2c.chunk_bytes,
            .read = if (kind == .read) i2c.chunk_bytes else 0,
        }, machine.poll().?);
    }
}

test "S31 I2C retains a recorded END across deferred launch" {
    for ([_]bool{ false, true }) |reading| {
        var machine: i2c.Machine = .{};
        try machine.claim();
        const generation = try machine.start(0x42, if (reading) 0 else 40, if (reading) 40 else 0);
        // Untimed service records END without starting more payload.
        const step = machine.record(.{ .boundary = true, .rx_available = i2c.chunk_bytes });
        try std.testing.expectEqual(i2c.Action.none, step.action);
        try std.testing.expectEqual(@as(u8, if (reading) i2c.chunk_bytes else 0), step.drain);
        try std.testing.expect(!machine.segment_open);
        try std.testing.expectEqual(@as(u8, 0), machine.record(.{}).drain);

        // The stop budget can expire at this boundary. Recovery reports
        // the same prefix that the original record step drained.
        var expired = machine;
        try expired.cancel();
        expired.failed_stop();
        try expired.recover(true);
        try std.testing.expectEqual(i2c.Completion{
            .generation = generation,
            .outcome = .timeout,
            .written = if (reading) 0 else i2c.chunk_bytes,
            .read = step.drain,
        }, expired.poll().?);

        // With a fresh budget, cancellation sends the correct list even
        // though the END event has already been acknowledged.
        try machine.cancel();
        try std.testing.expectEqual(i2c.Action.send_stop, machine.continue_at_end());
        try std.testing.expectEqual(@as(u4, if (reading) 2 else 1), machine.segment.count);
    }
}

test "S31 I2C keeps a finished list when END times out" {
    for ([_]bool{ false, true }) |reading| {
        for ([_]u32{ i2c.events.time_out, i2c.events.scl_st_to, i2c.events.scl_main_st_to }) |timeout| {
            var machine: i2c.Machine = .{};
            try machine.claim();
            const generation = try machine.start(0x42, if (reading) 0 else 40, if (reading) 40 else 0);
            // SCL held low at END times out before the next service.
            const raw = i2c.events.end_detect | timeout;
            const step = machine.reconcile(i2c.Snapshot.decode(raw, false, if (reading) i2c.chunk_bytes else 0, 0xff));
            try std.testing.expectEqual(i2c.Action.reset_fsm, step.action);
            try std.testing.expectEqual(@as(u8, if (reading) i2c.chunk_bytes else 0), step.drain);
            _ = machine.reconcile(i2c.Snapshot.decode(0, false, 0, 0));
            try std.testing.expectEqual(i2c.Completion{
                .generation = generation,
                .outcome = .timeout,
                .written = if (reading) 0 else i2c.chunk_bytes,
                .read = step.drain,
            }, machine.poll().?);
        }
    }
}
