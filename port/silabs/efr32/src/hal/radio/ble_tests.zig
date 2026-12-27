//! Events and entry points of docs/design/efr32-ble.md, tables 3 and 4.
const std = @import("std");
const testing = std.testing;
const fake = @import("ble_fake_controller.zig");
const radio = &fake.radio;
const driver = &fake.driver;
const command = &[_]u8{ 3, 12, 0 };
const acl = &[_]u8{ 1, 0, 1, 0, 7 };
const event = &[_]u8{ 4, 14, 1, 9 };
const data = &([_]u8{2} ++ acl.*);

test {
    _ = @import("ble_memory_tests.zig");
    _ = @import("ble_random.zig");
    _ = @import("ble_crypto.zig");
}

fn enabled() !void {
    fake.reset();
    try driver.enable();
    try testing.expect(radio.sw0_enabled);
}

fn failed() !void {
    const before = radio.calls_started;
    const hci = driver.transport();
    try testing.expect(driver.packet_ready());
    try testing.expectError(error.TransportFailed, hci.receive(100));
    try testing.expectError(error.TransportFailed, hci.send_command(command));
    try testing.expectError(error.TransportFailed, hci.send_acl(acl));
    try testing.expectError(error.ControllerFailed, driver.enable());
    try testing.expectEqual(radio.now / 1000, hci.now_ms());
    radio.pending = false;
    driver.raise_events(1);
    try testing.expect(!radio.pending);
    radio.radio_enabled = true;
    driver.radio_interrupt(fake.interrupt);
    try testing.expect(!radio.radio_enabled);
    radio.sw0_enabled = true;
    fake.sw0();
    try testing.expect(!radio.sw0_enabled);
    driver.transmit(data);
    try testing.expectError(error.TransportFailed, hci.receive(0));
    try testing.expectEqual(before, radio.calls_started);
    try testing.expectEqual(before, radio.calls_finished);
}

test "a fault after admission, during the call and after acceptance" {
    const Call = enum { command_send, acl_send, receive, sw0, rail, start };
    for (std.enums.values(Call)) |call| {
        inline for (.{ .unmask, .middle, .end }) |point| {
            fake.reset();
            if (call == .start) try driver.begin_enable() else try driver.enable();
            const hci = driver.transport();
            if (call == .receive) driver.transmit(event);
            if (call == .sw0) driver.raise_events(3);
            const before = radio.calls_started;
            radio.at = point;
            // The first section in receive takes the packet, the second admits completion.
            if (call == .receive and point == .unmask) radio.skip = 1;
            switch (call) {
                .command_send => try hci.send_command(command),
                .acl_send => try hci.send_acl(acl),
                .receive => try testing.expectEqualSlices(u8, event[1..], (try hci.receive(0)).data()),
                .sw0 => fake.sw0(),
                .rail => driver.radio_interrupt(fake.interrupt),
                .start => try testing.expectError(error.ControllerFailed, driver.start()),
            }
            try testing.expectEqual(before + 1, radio.calls_finished);
            try testing.expectEqual(@as(u32, 42), driver.fault().?.rail);
            if (call == .command_send or call == .acl_send) try testing.expectEqual(1, radio.accepted);
            if (call == .receive) try testing.expectEqual(1, radio.completed);
            if (call == .sw0) try testing.expectEqual(3, radio.processed[0]);
            try failed();
        }
    }
}

test "a fault before completion leaves the copy with the host" {
    try enabled();
    driver.transmit(event);
    radio.at = .unmask;
    try testing.expectEqualSlices(u8, event[1..], (try driver.transport().receive(0)).data());
    try testing.expectEqual(0, radio.completed);
    try failed();
}

test "a refusal stays a refusal even if an interrupt faults" {
    for ([_]i16{ -1, -2 }) |answer| {
        try enabled();
        radio.answer = answer;
        radio.at = .middle;
        try testing.expectError(if (answer == -1) error.NoBuffer else error.InvalidPacket, driver.transport().send_acl(acl));
        try testing.expectEqual(0, radio.accepted);
        try failed();
    }
}

test "events before the take coalesce and events during processing pend another SW0" {
    inline for (.{ .unmask, .middle, .end }) |point| {
        try enabled();
        driver.raise_events(1);
        driver.raise_events(2);
        try testing.expect(radio.pending);
        radio.action = .raise;
        radio.at = point;
        fake.sw0();
        try testing.expect(radio.pending);
        fake.sw0();
        try testing.expectEqualSlices(u32, &.{ 3, 5 }, radio.processed[0..radio.runs]);
        try testing.expect(!radio.pending);
        fake.sw0();
        try testing.expectEqual(2, radio.runs);
    }
}

test "a packet inside receive by the library and another inside completion" {
    inline for (.{ .middle, .end }) |point| {
        try enabled();
        const hci = driver.transport();
        radio.action = .deliver;
        radio.packet = event;
        radio.at = point;
        try hci.send_command(command);
        try testing.expectEqualSlices(u8, &.{ 1, 3, 12, 0 }, radio.sent[0..radio.len]);
        try testing.expect(driver.packet_ready());
        radio.packet = data;
        radio.at = point;
        const first = try hci.receive(0);
        try testing.expectEqual(.event, first.kind);
        try testing.expectEqualSlices(u8, event[1..], first.data());
        const second = try hci.receive(0);
        try testing.expectEqual(.acl, second.kind);
        try testing.expectEqualSlices(u8, acl, second.data());
        try testing.expectEqual(2, radio.completed);
        try testing.expect(!driver.packet_ready());
        try testing.expectError(error.Timeout, hci.receive(0));
        try testing.expectEqual(0, radio.waits);
        try hci.send_acl(acl);
        try testing.expectEqualSlices(u8, data, radio.sent[0..radio.len]);
    }
}

test "off, preparation rolled back, interrupts and a handover while starting" {
    fake.reset();
    const hci = driver.transport();
    try testing.expectEqual(12, hci.now_ms());
    try testing.expectError(error.NotEnabled, hci.send_command(command));
    try testing.expectError(error.NotEnabled, hci.send_acl(acl));
    try testing.expectError(error.NotEnabled, hci.receive(10));
    try testing.expect(!driver.packet_ready() and driver.fault() == null);
    try driver.begin_enable();
    try testing.expect(driver.starting());
    driver.cancel_enable();
    try testing.expect(!driver.starting());
    try driver.begin_enable();
    driver.radio_interrupt(fake.interrupt);
    driver.raise_events(8);
    fake.sw0();
    try testing.expectEqual(8, radio.processed[0]);
    driver.transmit(event);
    try driver.start();
    try testing.expect(!driver.starting());
    try testing.expectEqual(3, radio.calls_finished);
    try testing.expectError(error.AlreadyEnabled, driver.enable());
    try testing.expectEqualSlices(u8, event[1..], (try hci.receive(0)).data());
    try testing.expect(driver.fault() == null);
}

test "a full slot faults even during start and survives failure exactly once" {
    for ([_]bool{ true, false }) |starting| {
        fake.reset();
        if (starting) try driver.begin_enable() else try driver.enable();
        driver.transmit(event);
        driver.transmit(data);
        driver.fail(.{ .rail = 2 });
        driver.transmit(data);
        try testing.expect(driver.fault().? == .slot_full);
        try testing.expect(!radio.radio_enabled and !radio.sw0_enabled);
        try testing.expectEqualSlices(u8, event[1..], (try driver.transport().receive(0)).data());
        try testing.expectEqual(0, radio.completed);
        try failed();
    }
}

test "library start error and unknown receive result keep their codes" {
    fake.reset();
    radio.start_status = 17;
    try testing.expectError(error.ControllerFailed, driver.enable());
    try testing.expectEqual(17, driver.fault().?.start);
    try failed();
    try enabled();
    radio.answer = -7;
    try testing.expectError(error.TransportFailed, driver.transport().send_command(command));
    try testing.expectEqual(-7, driver.fault().?.hci);
    try failed();
}

test "timeout, packet and fault wake a waiting foreground" {
    try enabled();
    const hci = driver.transport();
    try testing.expectError(error.Timeout, hci.receive(3));
    try testing.expectEqual(3, radio.waits);
    radio.at = .wake;
    radio.action = .deliver;
    radio.packet = event;
    try testing.expectEqualSlices(u8, event[1..], (try hci.receive(10)).data());
    radio.at = .wake;
    radio.action = .fail;
    try testing.expectError(error.TransportFailed, hci.receive(10));
    try testing.expectEqual(5, radio.waits);
}

test "short, long and inconsistent command, event and ACL lengths" {
    try enabled();
    const hci = driver.transport();
    const long = [_]u8{ 2, 1, 0, 1, 1 } ++ @as([257]u8, @splat(0));
    for ([_][]const u8{ &.{}, &.{ 1, 2 }, &.{ 1, 2, 1 }, &.{ 1, 2, 0, 3 }, long[1..] }) |bad|
        try testing.expectError(error.InvalidPacket, hci.send_command(bad));
    for ([_][]const u8{ &.{}, acl[0..3], acl[0..4], &.{ 1, 0, 0, 0, 1 }, long[1..] }) |bad|
        try testing.expectError(error.InvalidPacket, hci.send_acl(bad));
    try testing.expectEqual(1, radio.calls_started);
    const packets = [_][]const u8{ &.{}, &.{ 1, 0, 0, 0 }, event[0..2], event[0..3], &.{ 4, 14, 0, 9 }, data[0..4], data[0..5], &.{ 2, 1, 0, 0, 0, 7 }, &long };
    for (packets) |bad| {
        driver.transmit(bad);
        try testing.expectError(error.InvalidPacket, hci.receive(0));
    }
    try testing.expectEqual(packets.len, radio.completed);
    const max = [_]u8{ 2, 1, 0, 0, 1 } ++ @as([256]u8, @splat(0));
    try hci.send_acl(max[1..]);
    driver.transmit(&max);
    try testing.expectEqualSlices(u8, max[1..], (try hci.receive(0)).data());
}

test "an event after SW0 entry but before the take leaves an empty second interrupt" {
    try enabled();
    driver.raise_events(1);
    radio.pending = false;
    driver.raise_events(2);
    driver.sw0();
    try testing.expect(radio.pending);
    fake.sw0();
    try testing.expectEqualSlices(u32, &.{3}, radio.processed[0..radio.runs]);
}

test "a fault before start cannot be rolled back or admit the library" {
    fake.reset();
    try driver.begin_enable();
    driver.fail(.{ .rail = 23 });
    driver.cancel_enable();
    try testing.expectError(error.ControllerFailed, driver.start());
    try testing.expectEqual(0, radio.calls_started);
    try testing.expectEqual(23, driver.fault().?.rail);
    try failed();
    fake.reset();
    try testing.expectError(error.ControllerFailed, driver.start());
    try testing.expect(driver.fault().? == .unexpected_start);
    try failed();
}

test "a rejected command leaves the transport usable and an unknown answer faults" {
    try enabled();
    const hci = driver.transport();
    radio.answer = -1;
    try testing.expectError(error.NoBuffer, hci.send_command(command));
    radio.answer = -2;
    try testing.expectError(error.InvalidPacket, hci.send_command(command));
    radio.answer = 1;
    try testing.expectError(error.TransportFailed, hci.send_acl(acl));
    try testing.expectEqual(1, driver.fault().?.hci);
    try testing.expectEqual(0, radio.accepted);
    try failed();
}

test "a packet accepted just before a fault is drained before TransportFailed" {
    try enabled();
    radio.action = .deliver;
    radio.packet = event;
    radio.at = .end;
    try driver.send_acl(acl);
    driver.fail(.{ .rail = 3 });
    try testing.expectEqualSlices(u8, event[1..], (try driver.receive(0)).data());
    try testing.expectEqual(0, radio.completed);
    try failed();
}
