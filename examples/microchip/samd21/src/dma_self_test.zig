//! Moves data with every DMA channel and stops transfers at every point. See README.md for the
//! checks and the record. "DS" is DS40001882L.
const std = @import("std");
const microzig = @import("microzig");
const self_test = @import("self_test.zig");
const ring_checks = @import("dma_ring_checks.zig");
const hal = microzig.hal;
const dmac = hal.dmac;
const spi = &microzig.chip.peripherals.SERCOM3.SPIM;

pub const panic = self_test.panic;
pub const std_options = microzig.std_options(.{});
pub const microzig_options: microzig.Options = .{
    .hal = .{ .clock = self_test.clock },
    .interrupts = .{
        .HardFault = self_test.hard_fault,
        .DMAC = .{ .c = dmac.interrupt },
        .USB = self_test.usb_interrupt,
    },
};
comptime {
    _ = microzig.export_startup();
}

const Check = enum(u4) {
    claims,
    copies,
    stop_before_first_beat,
    stop_between_triggers,
    stop_in_block,
    bus_error,
    active_trigger,
    beat_cost,
    ring_from_memory,
    ring_beats,
    ring_restart,
    ring_late,
    ring_order,
    ring_bus_error,
};

/// Where the test is, for the record of a hang.
const Step = enum(u32) {
    startup,
    claims,
    copies,
    stop_before_first_beat,
    stop_between_triggers,
    beat_cost,
    active_trigger,
    stop_in_block,
    level_trigger,
    ring_from_memory,
    ring_beats,
    ring_restart,
    ring_late,
    ring_order,
    bus_error,
    ring_bus_error,
    record,
    blink,
};

var current_step: Step = .claims;

fn enter(step: Step) void {
    current_step = step;
    self_test.enter(step);
}

/// Of the DMAC's other channels, four are for the two rings and one is the driver's own.
const channel_count = 7;
const magic = 0x31324d44; // "DM21"

const Record = extern struct {
    magic: u32 = magic,
    version: u32 = 3,
    pass: u32 = 0,
    fail: u32 = 0,
    nominal_hz: u32 = hal.clocks.main_hz,
    /// For each beat size, a bit for each channel that failed with `poll`, and from bit 16 on with
    /// the interrupt.
    copy_failures: [3]u32 = @splat(0),
    /// `Outcome` of each stop test, and of a bus error with a transfer after it on the same channel.
    outcomes: [4]u32 = @splat(@backingInt(Outcome.not_run)),
    /// Beats that the receive channel had moved when it was stopped in the middle of its block.
    beats_before_stop: u32 = 0,
    /// What the bus error test got: 0 nothing, 1 done, 2 bus error.
    bus_error_result: u32 = 0,
    /// Core clock cycles from a software trigger to the new value in memory, for one word.
    beat_cycles_min: u32 = 0xffff_ffff,
    beat_cycles_max: u32 = 0,
    /// The same measurement without a transfer: the cost of the measurement.
    empty_cycles: u32 = 0,
    /// A transfer from memory to memory with a trigger that stays active: beats moved, and cycles
    /// until its end. It shows whether an active request is taken again after each beat.
    level_beats: u32 = 0,
    level_cycles: u32 = 0,
    /// `Outcome` of a bus error with a transfer after it on another channel, with one that another
    /// channel had begun before, and with one that ran before anybody handled the error.
    other_outcomes: [3]u32 = @splat(@backingInt(Outcome.not_run)),
    rings: ring_checks.Results = .{},
    reserved: [3]u32 = @splat(0),
    checksum: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(Record) == 3 * hal.flash.page_size);
    }

    fn mark(record: *Record, check: Check, passed: bool) void {
        self_test.mark(record, check, passed);
    }
};

const Outcome = enum(u32) {
    ok,
    not_run,
    /// The first transfer did not start, or did not move the beats expected of it.
    first_transfer,
    stop_timeout,
    /// The transfer after the stop on the same channel failed.
    next_transfer,
    /// The first destination changed after the stop.
    late_write,
};

pub fn init() void {
    self_test.init(.{ .name = "dma", .magic = magic, .console = .windows });
}

pub fn main() void {
    enter(.claims);
    self_test.region.erase_row(self_test.row) catch {};
    var record: Record = .{};
    run(&record);
    self_test.finish(Step, &record, self_test.all_checks(Check), true);
}

fn run(record: *Record) void {
    var channels: [channel_count]dmac.Channel = undefined;
    for (&channels) |*channel| {
        channel.* = dmac.claim() catch return record.mark(.claims, false);
    }
    var rings: [2]dmac.Ring = undefined;
    for (&rings) |*ring| {
        ring.* = dmac.claim_ring() catch return record.mark(.claims, false);
    }
    record.mark(.claims, is_no_channel(dmac.claim()) and is_no_channel(dmac.claim_ring()));

    for (channels) |channel| {
        // For each channel, since a copy that fails takes long.
        enter(.copies);
        inline for (.{ u8, u16, u32 }, 0..) |Beat, size| {
            const bit = @as(u32, 1) << channel.number;
            if (!copy(Beat, channel, 5 + size, .poll)) record.copy_failures[size] |= bit;
            if (!copy(Beat, channel, 9 - size, .interrupt)) record.copy_failures[size] |= bit << 16;
        }
    }
    record.mark(.copies, std.mem.allEqual(u32, &record.copy_failures, 0));

    const channel = channels[4];
    enter(.stop_before_first_beat);
    record.outcomes[0] = @backingInt(stop_software_transfer(channel, 0));
    record.mark(.stop_before_first_beat, record.outcomes[0] == 0);
    enter(.stop_between_triggers);
    record.outcomes[1] = @backingInt(stop_software_transfer(channel, 3));
    record.mark(.stop_between_triggers, record.outcomes[1] == 0);

    enter(.beat_cost);
    measure_beat(record, channel);

    enter(.active_trigger);
    if (start_spi()) {
        record.mark(.active_trigger, send_byte(channel));
        enter(.stop_in_block);
        record.outcomes[2] = @backingInt(stop_in_block(record, channels[0], channel));
        record.mark(.stop_in_block, record.outcomes[2] == 0);
        enter(.level_trigger);
        measure_level_trigger(record, channel);
    } else |_| {
        record.mark(.active_trigger, false);
        record.mark(.stop_in_block, false);
    }

    // The rings use one of its registers. Without it their first check fails.
    stop_spi() catch {};
    run_rings(record, rings, &channels);

    // Last, since a bus error changes the state of the whole controller.
    enter(.bus_error);
    record.outcomes[3] = @backingInt(outcome: {
        const refused = refused_access(record, channel, .poll);
        break :outcome if (refused == .ok) after_stop(channel, &.{}) else refused;
    });
    record.other_outcomes[0] = @backingInt(outcome: {
        const refused = refused_access(record, channel, .interrupt);
        break :outcome if (refused == .ok) after_stop(channels[6], &.{}) else refused;
    });
    record.other_outcomes[1] = @backingInt(bus_error_during_transfer(record, channel, channels[6]));
    record.other_outcomes[2] = @backingInt(transfer_before_recovery(channel, channels[6]));
    record.mark(.bus_error, record.outcomes[3] == 0 and std.mem.allEqual(u32, &record.other_outcomes, 0));
    enter(.ring_bus_error);
    failing_access = .{ .record = record, .channel = channel };
    record.mark(.ring_bus_error, ring_checks.run(&record.rings, 5, check_ring_bus_errors));
}

const FailingAccess = struct {
    record: *Record,
    channel: dmac.Channel,

    pub fn run(access: FailingAccess) bool {
        return refused_access(access.record, access.channel, .poll) == .ok;
    }
};
var failing_access: FailingAccess = undefined;

fn check_ring_bus_errors(results: *ring_checks.Results) void {
    ring_checks.check_bus_errors(results, reserved_address, failing_access);
}

fn run_rings(record: *Record, rings: [2]dmac.Ring, channels: []const dmac.Channel) void {
    ring_checks.prepare(rings, channels, clear_watchdog);
    const results = &record.rings;
    inline for (.{ .ring_from_memory, .ring_beats, .ring_restart, .ring_late, .ring_order }, .{
        ring_checks.check_from_memory,
        ring_checks.check_beats,
        ring_checks.check_restarts,
        ring_checks.check_late,
        ring_checks.check_order,
    }, 0..) |name, check, index| {
        enter(name);
        record.mark(name, ring_checks.run(results, index, check));
    }
}

fn clear_watchdog() void {
    enter(current_step);
}

fn is_no_channel(claimed: anytype) bool {
    return if (claimed) |_| false else |err| err == error.NoChannel;
}

/// More than any of the waited-for events takes, at one read of memory for each turn.
const wait_limit = 100_000;

var completions: u32 = 0;

fn count_completion(context: ?*anyopaque, result: dmac.Result) void {
    const counter: *volatile u32 = @ptrCast(@alignCast(context.?));
    counter.* += if (result == .done) 1 else 0x100;
}

const guard = 4;
const Ending = enum { poll, interrupt };

/// One transfer from memory to memory by software trigger. It checks each beat after its own
/// trigger, the memory on both sides and that there is one result.
fn copy(comptime Beat: type, channel: dmac.Channel, count: usize, ending: Ending) bool {
    var source: [16]Beat = undefined;
    // `volatile`, since the DMAC writes it.
    var memory: [16 + 2 * guard]Beat = undefined;
    for (&source, 0..) |*value, i| value.* = @truncate(0x8142_2418 +% i * 0x0123_4567);
    const untouched: Beat = @truncate(0xa5a5_a5a5);
    const destination: *volatile [16 + 2 * guard]Beat = &memory;
    for (destination) |*value| value.* = untouched;
    completions = 0;
    const counter: *volatile u32 = &completions;

    channel.start(.{
        .source = .{ .increment = @intFromPtr(&source) },
        .destination = .{ .increment = @intFromPtr(&memory[guard]) },
        .beat = switch (Beat) {
            u8 => .byte,
            u16 => .half_word,
            u32 => .word,
            else => comptime unreachable,
        },
        .count = count,
        .trigger = .software,
        .on_done = if (ending == .interrupt) .init(count_completion, &completions) else null,
    }) catch return false;
    for (0..count) |i| {
        if (destination[guard + i] != untouched) return stop_failed(channel);
        channel.trigger();
        if (!wait_for_change(Beat, &destination[guard + i], untouched)) return stop_failed(channel);
    }
    switch (ending) {
        .poll => if (wait_for_result(channel) != .done) return stop_failed(channel),
        .interrupt => for (0..wait_limit) |_| {
            if (counter.* != 0) break;
        } else return stop_failed(channel),
    }
    if (channel.poll() != null) return false;
    if (counter.* != @intFromBool(ending == .interrupt)) return false;

    for (destination, 0..) |value, i| {
        const moved = i >= guard and i < guard + count;
        if (value != if (moved) source[i - guard] else untouched) return false;
    }
    return true;
}

/// The buffers are on the caller's stack, so a failed transfer must not go on.
fn stop_failed(channel: dmac.Channel) bool {
    channel.stop() catch @panic("a DMA channel does not stop");
    return false;
}

fn wait_for_change(comptime Beat: type, address: *const volatile Beat, old: Beat) bool {
    for (0..wait_limit) |_| {
        if (address.* != old) return true;
    }
    return false;
}

fn wait_for_result(channel: dmac.Channel) ?dmac.Result {
    for (0..wait_limit) |_| {
        if (channel.poll()) |result| return result;
    }
    return null;
}

/// Checks that a stopped channel serves the next transfer and leaves the first destination alone.
fn after_stop(channel: dmac.Channel, first: []const volatile u8) Outcome {
    var snapshot: [block]u8 = undefined;
    for (first, 0..) |value, i| snapshot[i] = value;
    // More triggers than the stopped block had beats left would show here.
    if (!copy(u16, channel, 11, .poll) or !copy(u32, channel, 3, .interrupt)) return .next_transfer;
    for (first, 0..) |value, i| {
        if (value != snapshot[i]) return .late_write;
    }
    return .ok;
}

const block = 256;
const filler = 0xa5;

fn stop_software_transfer(channel: dmac.Channel, beats: usize) Outcome {
    const source: [8]u8 = .{ 1, 2, 3, 4, 5, 6, 7, 8 };
    var memory: [8]u8 = undefined;
    const destination: *volatile [8]u8 = &memory;
    for (destination) |*value| value.* = filler;
    channel.start(.{
        .source = .{ .increment = @intFromPtr(&source) },
        .destination = .{ .increment = @intFromPtr(&memory) },
        .beat = .byte,
        .count = source.len,
        .trigger = .software,
    }) catch return .first_transfer;
    for (0..beats) |i| {
        channel.trigger();
        if (!wait_for_change(u8, &destination[i], filler)) {
            _ = stop_failed(channel);
            return .first_transfer;
        }
    }
    const early = channel.poll();
    channel.stop() catch return .stop_timeout;
    if (early != null) return .first_transfer;
    for (destination, 0..) |value, i| {
        if (value != if (i < beats) source[i] else filler) return .first_transfer;
    }
    return after_stop(channel, destination);
}

/// DS Figure 9-1. No bus client answers here.
const reserved_address = 0x5000_0000;

/// Its one result must be the error, and the channel must be idle after it.
fn refused_access(record: *Record, channel: dmac.Channel, ending: Ending) Outcome {
    const source: [4]u8 = .{ 1, 2, 3, 4 };
    completions = 0;
    const counter: *volatile u32 = &completions;
    channel.start(.{
        .source = .{ .increment = @intFromPtr(&source) },
        .destination = .{ .fixed = reserved_address },
        .beat = .byte,
        .count = source.len,
        .trigger = .software,
        .on_done = if (ending == .interrupt) .init(count_completion, &completions) else null,
    }) catch return .first_transfer;
    channel.trigger();
    const result: ?dmac.Result = switch (ending) {
        .poll => wait_for_result(channel),
        .interrupt => for (0..wait_limit) |_| {
            if (counter.* != 0) break if (counter.* == 0x100) .bus_error else .done;
        } else null,
    };
    record.bus_error_result = if (result) |value| switch (value) {
        .done => 1,
        .bus_error => 2,
    } else 0;
    channel.stop() catch return .stop_timeout;
    return if (result == .bus_error) .ok else .first_transfer;
}

/// The other channel has moved some of its beats when the bus error comes, and moves the rest after it.
fn bus_error_during_transfer(record: *Record, failing: dmac.Channel, other: dmac.Channel) Outcome {
    const source: [8]u8 = .{ 11, 12, 13, 14, 15, 16, 17, 18 };
    var memory: [8]u8 = undefined;
    const destination: *volatile [8]u8 = &memory;
    for (destination) |*value| value.* = filler;
    other.start(.{
        .source = .{ .increment = @intFromPtr(&source) },
        .destination = .{ .increment = @intFromPtr(&memory) },
        .beat = .byte,
        .count = source.len,
        .trigger = .software,
    }) catch return .first_transfer;
    for (0..source.len) |i| {
        if (i == 3) {
            const refused = refused_access(record, failing, .poll);
            if (refused != .ok) {
                _ = stop_failed(other);
                return refused;
            }
        }
        other.trigger();
        if (!wait_for_change(u8, &destination[i], filler)) {
            _ = stop_failed(other);
            return if (i < 3) .first_transfer else .next_transfer;
        }
    }
    if (wait_for_result(other) != .done) {
        _ = stop_failed(other);
        return .next_transfer;
    }
    for (destination, source) |value, expected| {
        if (value != expected) return .next_transfer;
    }
    return .ok;
}

/// The DMAC completes the other channel's transfer without a copy. Its owner must not hear `done`.
fn transfer_before_recovery(failing: dmac.Channel, other: dmac.Channel) Outcome {
    const source: u32 = 0x5a5a_1234;
    var memory: u32 = 0;
    const destination: *volatile u32 = &memory;
    for ([_]dmac.Channel{ failing, other }, [_]u32{ reserved_address, @intFromPtr(&memory) }) |channel, address| {
        channel.start(.{
            .source = .{ .fixed = @intFromPtr(&source) },
            .destination = .{ .fixed = address },
            .beat = .word,
            .count = 1,
            .trigger = .software,
        }) catch return .first_transfer;
        channel.trigger();
        // Far longer than a beat. Asking the first channel for its result would handle the error.
        _ = wait_for_change(u32, destination, 0);
    }
    const result = wait_for_result(other);
    const copied = destination.* == source;
    if (wait_for_result(failing) != .bus_error) return .first_transfer;
    failing.stop() catch return .stop_timeout;
    other.stop() catch return .stop_timeout;
    if (result != .bus_error and !(result == .done and copied)) return .first_transfer;
    return after_stop(other, &.{});
}

/// SERCOM3 as an SPI host without pins: a source of transmit and receive triggers.
fn start_spi() error{ Timeout, ChannelInUse, ChannelLocked }!void {
    hal.clocks.enable_bus(.sercom3);
    try hal.clocks.connect(.SERCOM3_CORE, .GCLK0);
    spi.CTRLA.write_raw(1); // SWRST
    try spi_sync();
    // DS 27.6.2.1. The receive and transmit pads differ, and neither is attached to a pin.
    spi.CTRLA.write(spi_control(0));
    spi.BAUD.write(.{ .BAUD = hal.clocks.main_hz / 2 / 1_000_000 - 1 });
    spi.CTRLB.write_raw(1 << 17); // RXEN
    try spi_sync();
    spi.CTRLA.write(spi_control(1));
    try spi_sync();
}

/// Its registers stay readable and writable.
fn stop_spi() !void {
    spi.CTRLA.write(spi_control(0));
    try spi_sync();
}

fn spi_control(enable: u1) @TypeOf(spi.CTRLA.read()) {
    return .{
        .SWRST = 0,
        .ENABLE = enable,
        .MODE = .SPI_MASTER,
        .RUNSTDBY = 0,
        .IBON = 0,
        .DOPO = .PAD2,
        .DIPO = .PAD0,
        .FORM = .SPI_FRAME,
        .CPHA = @fromBackingInt(0),
        .CPOL = @fromBackingInt(0),
        .DORD = @fromBackingInt(0),
    };
}

fn spi_sync() error{Timeout}!void {
    for (0..1_000) |_| {
        if (spi.SYNCBUSY.raw == 0) return;
    }
    return error.Timeout;
}

/// The transmit request is active before the channel is enabled.
fn send_byte(channel: dmac.Channel) bool {
    if (spi.INTFLAG.read().DRE == 0) return false;
    const source: [2]u8 = .{ 0x35, 0xca };
    channel.start(.{
        .source = .{ .increment = @intFromPtr(&source) },
        .destination = .{ .fixed = @intFromPtr(&spi.DATA) },
        .beat = .byte,
        .count = source.len,
        .trigger = .sercom_transmit(3),
    }) catch return false;
    if (wait_for_result(channel) != .done) return stop_failed(channel);
    // Both characters go through the shift register, and are read so that none is left.
    for (source) |_| {
        for (0..wait_limit) |_| {
            if (spi.INTFLAG.read().RXC != 0) break;
        } else return false;
        _ = spi.DATA.raw;
    }
    return spi.INTFLAG.read().RXC == 0;
}

/// Stops a pair of channels while the SPI keeps both busy.
fn stop_in_block(record: *Record, transmit: dmac.Channel, receive: dmac.Channel) Outcome {
    const window = self_test.quiet();
    defer window.end();
    // The input has no pin. DS does not give its level, but it is not this pattern.
    const source: [block]u8 = @splat(0);
    var memory: [block]u8 = undefined;
    const destination: *volatile [block]u8 = &memory;
    for (destination) |*value| value.* = filler;
    receive.start(.{
        .source = .{ .fixed = @intFromPtr(&spi.DATA) },
        .destination = .{ .increment = @intFromPtr(&memory) },
        .beat = .byte,
        .count = block,
        .trigger = .sercom_receive(3),
        .priority = .level1,
    }) catch return .first_transfer;
    if (transmit.start(.{
        .source = .{ .increment = @intFromPtr(&source) },
        .destination = .{ .fixed = @intFromPtr(&spi.DATA) },
        .beat = .byte,
        .count = block,
        .trigger = .sercom_transmit(3),
    })) |_| {} else |_| {
        _ = stop_failed(receive);
        return .first_transfer;
    }
    const moving = wait_for_change(u8, &destination[20], filler);
    receive.stop() catch return .stop_timeout;
    transmit.stop() catch return .stop_timeout;
    for (destination) |value| record.beats_before_stop += @intFromBool(value != filler);
    if (!moving or record.beats_before_stop == block) return .first_transfer;

    const outcome = after_stop(transmit, destination);
    return if (outcome == .ok) after_stop(receive, destination) else outcome;
}

fn measure_beat(record: *Record, channel: dmac.Channel) void {
    const source: u32 = 0x5a5a_1234;
    var memory: u32 = 0;
    const destination: *volatile u32 = &memory;
    var completed = true;
    for (0..16) |_| {
        destination.* = 0;
        channel.start(.{
            .source = .{ .fixed = @intFromPtr(&source) },
            .destination = .{ .fixed = @intFromPtr(&memory) },
            .beat = .word,
            .count = 1,
            .trigger = .software,
        }) catch {
            completed = false;
            break;
        };
        const cs = microzig.interrupt.enter_critical_section();
        const start = self_test.cycle_counter();
        channel.trigger();
        const changed = wait_for_change(u32, destination, 0);
        const cycles = self_test.cycles_since(start);
        const empty_start = self_test.cycle_counter();
        _ = wait_for_change(u32, destination, 0);
        record.empty_cycles = self_test.cycles_since(empty_start);
        cs.leave();
        if (!changed or wait_for_result(channel) != .done) {
            _ = stop_failed(channel);
            completed = false;
            break;
        }
        record.beat_cycles_min = @min(record.beat_cycles_min, cycles);
        record.beat_cycles_max = @max(record.beat_cycles_max, cycles);
    }
    // One NeoPixel byte lasts 128 cycles at 48 MHz. Its channel can wait for the beat in progress and for a word of the
    // driver's own, so three have to fit.
    record.mark(.beat_cost, completed and record.beat_cycles_max -| record.empty_cycles < 128 / 3);
}

fn measure_level_trigger(record: *Record, channel: dmac.Channel) void {
    const window = self_test.quiet();
    defer window.end();
    const source: [block]u8 = @splat(1);
    var memory: [block]u8 = @splat(0);
    const destination: *volatile [block]u8 = &memory;
    const start = self_test.cycle_counter();
    channel.start(.{
        .source = .{ .increment = @intFromPtr(&source) },
        .destination = .{ .increment = @intFromPtr(&memory) },
        .beat = .byte,
        .count = block,
        .trigger = .sercom_transmit(3),
    }) catch return;
    for (0..1_000) |_| {
        if (channel.poll() != null) break;
    }
    record.level_cycles = self_test.cycles_since(start);
    channel.stop() catch @panic("a DMA channel does not stop");
    for (destination) |value| record.level_beats += value;
}
