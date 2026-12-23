//! Finite SRAM DMA contract. IDF v6.1.1 esp_hal_dma/include/hal/dma_types.h
//! and esp_hal_dma/esp32s31/include/hal/{gdma,ahb_dma}_ll.h.
const std = @import("std");

pub const Bus = enum { ahb, axi, lp_ahb };
pub const Direction = enum { tx, rx };
pub const Phase = enum { off, ready, active, draining, stopping, fault };
pub const Outcome = enum { success, cancelled, timeout, dma_fault };
pub const Completion = struct { generation: u64, outcome: Outcome, valid_bytes: ?usize = null };
pub const Error = error{ Busy, Unavailable, Failed, GenerationExhausted, InvalidMemory, EmptyBuffer, InsufficientDescriptors, OverlappingMemory, InvalidDeadline, InvalidChannel, WrongBus, WrongDirection };
pub const max_descriptor_bytes = 4092;
pub const AhbDescriptor = extern struct { control: u32, buffer: u32, next: u32 };
pub const AxiDescriptor = extern struct { control: u32 align(8), buffer: u32, next: u32, reserved: u32 = 0 };
pub const owner_bit: u32 = 1 << 31;

pub fn descriptor_type(comptime bus: Bus) type {
    return if (bus == .axi) AxiDescriptor else AhbDescriptor;
}

pub fn pair_count(bus: Bus) u3 {
    return switch (bus) {
        .ahb => 5,
        .axi => 3,
        .lp_ahb => 2,
    };
}

pub fn memory_selector_mask(bus: Bus) u16 {
    // IDF ahb_dma_ll.h:25,29; axi_dma_ll.h:27.
    return switch (bus) {
        .ahb => 0x8200,
        .axi => 0xffc0,
        .lp_ahb => 0xfffc,
    };
}

/// This design's peripheral clients only. Other silicon clients remain absent.
/// IDF esp_hal_dma/esp32s31/include/hal/gdma_channel.h:12-20,28-34,45-65.
pub const Trigger = enum { i2s0_ch0, i2s0_ch1, i2s0_ch2, i2s0_ch3, i2s1_ch0, i2s1_ch1, i2s1_ch2, i2s1_ch3, rmt, spi2, spi3, adc };
pub const Attachment = struct { trigger: Trigger, direction: Direction };

pub fn attachment_bus(trigger: Trigger) Bus {
    return switch (trigger) {
        .spi2, .spi3 => .axi,
        .adc => .lp_ahb,
        else => .ahb,
    };
}

pub fn attachment_selector(bus: Bus, direction: Direction, attachment: Attachment) Error!u4 {
    if (attachment_bus(attachment.trigger) != bus) return error.WrongBus;
    if (direction != attachment.direction or (attachment.trigger == .adc and direction != .rx)) return error.WrongDirection;
    return switch (attachment.trigger) {
        .i2s0_ch0 => 1,
        .i2s0_ch1 => 2,
        .i2s0_ch2 => 3,
        .i2s0_ch3 => 4,
        .i2s1_ch0 => 5,
        .i2s1_ch1 => 6,
        .i2s1_ch2 => 7,
        .i2s1_ch3 => 8,
        .rmt => 10,
        .spi2 => 1,
        .spi3 => 2,
        .adc => 0,
    };
}

pub const Routes = struct {
    owners: [16][2]?*anyopaque = @splat(@splat(null)),

    pub fn attach(self: *Routes, pointer: *anyopaque, selector: u4, direction: Direction) Error!void {
        const owner = self.owners[selector][@backingInt(direction)];
        if (owner != null and owner != pointer) return error.Busy;
        self.release(pointer);
        self.owners[selector][@backingInt(direction)] = pointer;
    }

    pub fn release(self: *Routes, pointer: *anyopaque) void {
        for (&self.owners) |*pair| for (pair) |*owner| {
            if (owner.* == pointer) owner.* = null;
        };
    }
};

pub fn descriptor_count(bytes: usize) usize {
    return bytes / max_descriptor_bytes + @intFromBool(bytes % max_descriptor_bytes != 0);
}

pub const Region = struct { address: usize, bytes: usize };

pub const Budget = struct {
    start: u52,
    ticks: u52,
    polls: u32,

    pub fn init(start: u52, timeout_us: u32, polls: u32, ticks_per_us: u52) Error!Budget {
        const ticks = std.math.mul(u52, timeout_us, ticks_per_us) catch return error.InvalidDeadline;
        if (ticks == 0 or ticks >= @as(u52, 1) << 51 or polls == 0) return error.InvalidDeadline;
        return .{ .start = start, .ticks = ticks, .polls = polls };
    }

    pub fn elapsed(self: *const Budget, now: u52) bool {
        return now -% self.start >= self.ticks;
    }

    pub fn expired(self: *Budget, now: u52) bool {
        if (self.polls == 0 or self.elapsed(now)) return true;
        self.polls -= 1;
        return false;
    }
};

test "the elapsed check leaves the poll count alone" {
    const budget = try Budget.init(100, 10, 1, 16);
    try std.testing.expect(!budget.elapsed(259));
    try std.testing.expect(budget.elapsed(260));
    try std.testing.expectEqual(@as(u32, 1), budget.polls);
}

pub fn Channels(comptime pairs: usize) type {
    return struct {
        const Self = @This();
        owners: [pairs][2]?*anyopaque = @splat(@splat(null)),
        count: u8 = 0,

        pub fn can_claim(self: *const Self, index: usize, direction: Direction, pointer: *anyopaque) Error!void {
            if (index >= pairs) return error.InvalidChannel;
            if (self.owners[index][@backingInt(direction)] != null) return error.Busy;
            for (self.owners) |pair| for (pair) |owner| {
                if (owner == pointer) return error.Busy;
            };
        }

        pub fn claim(self: *Self, index: usize, direction: Direction, pointer: *anyopaque) Error!void {
            try self.can_claim(index, direction, pointer);
            self.owners[index][@backingInt(direction)] = pointer;
            self.count += 1;
        }

        pub fn release(self: *Self, index: usize, direction: Direction, pointer: *anyopaque) Error!void {
            if (index >= pairs or self.owners[index][@backingInt(direction)] != pointer) return error.Unavailable;
            self.owners[index][@backingInt(direction)] = null;
            self.count -= 1;
        }
    };
}

pub const Selectors = struct {
    owners: [16]?*anyopaque = @splat(null),

    pub fn claim(self: *Selectors, pointer: *anyopaque, available: u16) Error!u4 {
        for (self.owners) |owner| if (owner == pointer) return error.Busy;
        for (&self.owners, 0..) |*owner, i| {
            const selector: u4 = @intCast(i);
            if (owner.* == null and available & (@as(u16, 1) << selector) != 0) {
                owner.* = pointer;
                return selector;
            }
        }
        return error.Busy;
    }

    pub fn release(self: *Selectors, pointer: *anyopaque) void {
        for (&self.owners) |*owner| if (owner.* == pointer) {
            owner.* = null;
            return;
        };
    }

    pub fn contains(self: *const Selectors, pointer: *anyopaque) bool {
        for (self.owners) |owner| if (owner == pointer) return true;
        return false;
    }
};

pub fn combine(tx: Outcome, rx: Outcome) Outcome {
    for ([_]Outcome{ .dma_fault, .timeout, .cancelled }) |failure| {
        if (tx == failure or rx == failure) return failure;
    }
    return .success;
}

pub fn validate_region(region: Region, alignment: usize) Error!void {
    // soc/esp32s31/include/soc/soc.h:177-178. CPU-readable aliases,
    // flash, TCM and PSRAM are deliberately excluded.
    if (region.bytes == 0) return error.EmptyBuffer;
    if (alignment == 0) return error.InvalidMemory;
    if (region.address < 0x2f000000 or region.address >= 0x2f080000 or
        region.bytes > 0x2f080000 - region.address or region.address % alignment != 0)
        return error.InvalidMemory;
}

pub fn validate_disjoint(regions: []const Region) Error!void {
    for (regions, 0..) |region, i| {
        try validate_region(region, 1);
        for (regions[0..i]) |other| {
            if (region.address < other.address + other.bytes and other.address < region.address + region.bytes)
                return error.OverlappingMemory;
        }
    }
}

pub fn validate(comptime bus: Bus, storage: Region, buffer: Region, capacity: usize) Error!usize {
    const count = descriptor_count(buffer.bytes);
    if (capacity < count) return error.InsufficientDescriptors;
    if (storage.bytes != count * @sizeOf(descriptor_type(bus))) return error.InvalidMemory;
    try validate_region(storage, @alignOf(descriptor_type(bus)));
    try validate_disjoint(&.{ storage, buffer });
    return count;
}

pub fn fill(comptime bus: Bus, list: []descriptor_type(bus), list_address: u32, buffer_address: u32, bytes: usize, direction: Direction) void {
    var offset: usize = 0;
    for (list, 0..) |*descriptor, i| {
        const length: u32 = @intCast(@min(bytes - offset, max_descriptor_bytes));
        descriptor.* = .{
            .control = length | (if (direction == .tx) length << 12 else 0) |
                (if (direction == .tx and i + 1 == list.len) @as(u32, 1) << 30 else 0) | owner_bit,
            .buffer = buffer_address + @as(u32, @intCast(offset)),
            .next = if (i + 1 == list.len) 0 else list_address + @as(u32, @intCast((i + 1) * @sizeOf(descriptor_type(bus)))),
        };
        offset += length;
    }
}

pub const Snapshot = struct {
    progress: bool = false,
    eof: bool = false,
    failed: bool = false,
    idle: bool = false,
    returned: bool = false,
};

pub fn event_mask(bus: Bus, direction: Direction) u32 {
    return if (bus == .axi) (if (direction == .rx) 0x7ff else 0x3ff) else (if (direction == .rx) 0xff else 0x7f);
}

pub fn interrupt_snapshot(bus: Bus, direction: Direction, raw_status: u32) Snapshot {
    const raw = raw_status & event_mask(bus, direction);
    const failures: u32 = if (bus == .axi) (if (direction == .rx) 0x7fc else 0x3f4) else (if (direction == .rx) 0xfc else 0x74);
    return .{
        .progress = raw & @as(u32, if (direction == .rx) 1 else 3) != 0,
        .eof = raw & @as(u32, if (direction == .rx) 2 else 8) != 0,
        .failed = raw & failures != 0,
    };
}

/// A reserved terminal slot survives stop failure. Recovery establishes idle
/// before publishing that same generation's failure, never a second result.
pub const Machine = struct {
    phase: Phase = .off,
    generation: u64 = 0,
    terminal: ?Completion = null,
    outcome: ?Outcome = null,
    progress: u32 = 0,

    pub fn claim(self: *Machine) Error!void {
        if (self.phase != .off) return error.Busy;
        self.phase = .ready;
    }

    pub fn configure(self: *const Machine) Error!void {
        if (self.phase == .off) return error.Unavailable;
        if (self.phase == .fault) return error.Failed;
        if (self.phase != .ready or self.terminal != null) return error.Busy;
    }

    pub fn start(self: *Machine) Error!u64 {
        try self.configure();
        if (self.generation == std.math.maxInt(u64)) return error.GenerationExhausted;
        self.generation += 1;
        self.outcome = null;
        self.progress = 0;
        self.phase = .active;
        return self.generation;
    }

    pub fn reconcile(self: *Machine, snapshot: Snapshot, expired: bool) void {
        switch (self.phase) {
            .off, .fault => return,
            .ready => {
                if (snapshot.failed) {
                    if (self.terminal) |*terminal| {
                        if (terminal.outcome == .success or terminal.outcome == .cancelled) terminal.outcome = .dma_fault;
                        terminal.valid_bytes = null;
                        self.outcome = terminal.outcome;
                    }
                    self.phase = .fault;
                }
                return;
            },
            .active, .draining, .stopping => {},
        }
        if (snapshot.progress) self.progress +|= 1;
        if (snapshot.failed) {
            if (self.outcome == null or self.outcome == .success or self.outcome == .cancelled)
                self.outcome = .dma_fault;
            self.phase = .stopping;
        } else if (expired and self.phase != .stopping) {
            self.outcome = .timeout;
            self.phase = .stopping;
        } else if (snapshot.eof and self.outcome == null) {
            self.outcome = .success;
            self.phase = .draining;
        }
        if (snapshot.idle and snapshot.returned and self.outcome != null) self.finish();
    }

    /// Call only after reconciling latched hardware status under the same mask.
    pub fn cancel(self: *Machine) Error!void {
        switch (self.phase) {
            .off => return error.Unavailable,
            .fault => return error.Failed,
            .ready, .stopping => return,
            .draining => {},
            .active => self.outcome = .cancelled,
        }
        self.phase = .stopping;
    }

    pub fn failed_stop(self: *Machine) void {
        if (self.phase == .active or self.phase == .draining or self.phase == .stopping) {
            if (self.outcome == null or self.outcome == .success) self.outcome = .timeout;
            self.phase = .fault;
        }
    }

    pub fn recover(self: *Machine, exclusive: bool) Error!void {
        if (self.phase == .off) return error.Unavailable;
        if (!exclusive) return error.Failed;
        if (self.terminal != null) {
            if (self.phase != .fault) return error.Busy;
            self.phase = .ready;
            return;
        }
        if (self.phase == .ready) return;
        if (self.phase != .fault) return error.Busy;
        if (self.outcome != null) self.finish() else self.phase = .ready;
    }

    fn finish(self: *Machine) void {
        self.terminal = .{ .generation = self.generation, .outcome = self.outcome.? };
        self.phase = .ready;
    }

    pub fn poll(self: *Machine) ?Completion {
        const result = self.terminal;
        self.terminal = null;
        if (result != null) self.outcome = null;
        return result;
    }

    pub fn deinit(self: *Machine) Error!void {
        if (self.phase == .off) return;
        try self.configure();
        self.phase = .off;
    }
};

/// One compound result; a ready peer may be drained internally for exclusive
/// fault recovery while the caller's complete buffer loan stays reserved.
pub const Join = struct {
    tx: ?Completion = null,
    rx: ?Completion = null,

    pub fn pending(self: *const Join) bool {
        return self.tx != null or self.rx != null;
    }

    pub fn prepare_for_recovery(self: *Join, tx: *Machine, rx: *Machine) Error!void {
        for ([_]Phase{ tx.phase, rx.phase }) |phase| {
            if (phase == .off) return error.Unavailable;
            if (phase != .ready and phase != .fault) return error.Busy;
        }
        if (tx.phase == .ready and rx.phase == .ready and
            (tx.terminal != null or rx.terminal != null or self.pending())) return error.Busy;
        if (tx.terminal != null) self.tx = tx.poll();
        if (rx.terminal != null) self.rx = rx.poll();
    }

    pub fn take(self: *Join, tx: *Machine, rx: *Machine) Error!?Completion {
        if (tx.phase != .ready or rx.phase != .ready) return null;
        const output = self.tx orelse tx.terminal orelse return null;
        const input = self.rx orelse rx.terminal orelse return null;
        if (output.generation != input.generation) return error.Failed;
        _ = tx.poll();
        _ = rx.poll();
        self.* = .{};
        const outcome = combine(output.outcome, input.outcome);
        return .{ .generation = output.generation, .outcome = outcome, .valid_bytes = if (outcome == .success) input.valid_bytes else null };
    }
};

test "S31 finite descriptors validate every boundary before publication" {
    try std.testing.expectEqual(12, @sizeOf(AhbDescriptor));
    for ([_]usize{ 0, 1, 4092, 4093, 8184, 8185 }, [_]usize{ 0, 1, 1, 2, 2, 3 }) |bytes, expected|
        try std.testing.expectEqual(expected, descriptor_count(bytes));
    try validate_region(.{ .address = 0x2f07ffff, .bytes = 1 }, 1);
    try std.testing.expectError(error.InvalidMemory, validate_region(.{ .address = 0x2f07ffff, .bytes = 2 }, 1));
    try std.testing.expectError(error.InvalidMemory, validate_region(.{ .address = 0x2f000000, .bytes = std.math.maxInt(usize) }, 1));
    try std.testing.expectError(error.InvalidMemory, validate_region(.{ .address = 0x2f000001, .bytes = 12 }, 4));
    try std.testing.expectError(error.OverlappingMemory, validate_disjoint(&.{ .{ .address = 0x2f000000, .bytes = 16 }, .{ .address = 0x2f00000f, .bytes = 1 } }));
    try std.testing.expectError(error.InsufficientDescriptors, validate(.ahb, .{ .address = 0x2f000000, .bytes = 12 }, .{ .address = 0x2f001000, .bytes = 4093 }, 1));
    var list: [3]AhbDescriptor = undefined;
    fill(.ahb, &list, 0x2f000000, 0x2f001000, 8185, .tx);
    try std.testing.expectEqual(0x2f00000c, list[0].next);
    try std.testing.expectEqual(0x2f001ffc, list[1].buffer);
    try std.testing.expectEqual(0x2f002ff8, list[2].buffer);
    try std.testing.expectEqual(0xc0001001, list[2].control);
    try std.testing.expectEqual(0, list[2].next);
    fill(.ahb, &list, 0x2f000000, 0x2f001000, 8185, .rx);
    try std.testing.expectEqual(0x80000001, list[2].control);
}

test "S31 M2M leases reserve only documented dummy handshakes" {
    var selectors: Selectors = .{};
    var first: u8 = 0;
    var second: u8 = 0;
    var third: u8 = 0;
    try std.testing.expectEqual(9, try selectors.claim(&first, 0x8200));
    try std.testing.expectError(error.Busy, selectors.claim(&first, 0x8200));
    try std.testing.expectEqual(15, try selectors.claim(&second, 0x8200));
    try std.testing.expectError(error.Busy, selectors.claim(&third, 0x8200));
    selectors.release(&first);
    try std.testing.expect(!selectors.contains(&first));
    try std.testing.expect(selectors.contains(&second));
    try std.testing.expectEqual(9, try selectors.claim(&third, 0x8200));
    try std.testing.expectEqual(Outcome.dma_fault, combine(.cancelled, .dma_fault));
    try std.testing.expectEqual(Outcome.timeout, combine(.timeout, .success));
}

test "S31 directional channel leases reject stale handles and preserve siblings" {
    var channels: Channels(5) = .{};
    var tx: u8 = 0;
    var rx: u8 = 0;
    var stale: u8 = 0;
    try channels.claim(0, .tx, &tx);
    try channels.claim(0, .rx, &rx);
    try std.testing.expectEqual(2, channels.count);
    try std.testing.expectError(error.Busy, channels.claim(1, .tx, &tx));
    try std.testing.expectError(error.Busy, channels.claim(0, .tx, &stale));
    try std.testing.expectError(error.InvalidChannel, channels.claim(5, .tx, &stale));
    try std.testing.expectError(error.Unavailable, channels.release(0, .tx, &stale));
    try channels.release(0, .tx, &tx);
    try std.testing.expectEqual(1, channels.count);
    try std.testing.expect(channels.owners[0][@backingInt(Direction.rx)] == @as(*anyopaque, &rx));
    try channels.claim(0, .tx, &stale);
    try std.testing.expectError(error.Unavailable, channels.release(0, .tx, &tx));
    try channels.release(0, .tx, &stale);
    try channels.release(0, .rx, &rx);
    try std.testing.expectEqual(0, channels.count);
}

test "S31 DMA EOF arriving after service wins over cancellation" {
    var machine: Machine = .{};
    try machine.claim();
    const generation = try machine.start();
    machine.reconcile(.{}, false); // service sees no event yet
    // Hardware latches EOF before cancel takes its transition mask.
    machine.reconcile(.{ .eof = true }, false);
    try machine.cancel();
    machine.reconcile(.{ .idle = true, .returned = true }, false);
    try std.testing.expectEqual(Completion{ .generation = generation, .outcome = .success }, machine.poll().?);
    try std.testing.expect(machine.poll() == null);
}

test "S31 DMA reconciles EOF and errors before cancellation" {
    var machine: Machine = .{};
    try machine.claim();
    try std.testing.expectError(error.Busy, machine.claim());
    const generation = try machine.start();
    machine.reconcile(.{ .eof = true }, false);
    try machine.cancel();
    machine.reconcile(.{ .idle = true, .returned = true }, false);
    try std.testing.expectEqual(Completion{ .generation = generation, .outcome = .success }, machine.poll().?);
    try std.testing.expect(machine.poll() == null);
    _ = try machine.start();
    machine.reconcile(.{ .eof = true, .failed = true, .idle = true, .returned = true }, false);
    try std.testing.expectEqual(Outcome.dma_fault, machine.terminal.?.outcome);
    try std.testing.expectError(error.Busy, machine.start());
    _ = machine.poll();
    _ = try machine.start();
    try machine.cancel();
    machine.failed_stop();
    try std.testing.expect(machine.poll() == null);
    try std.testing.expectError(error.Failed, machine.start());
    try std.testing.expectError(error.Failed, machine.deinit());
    try std.testing.expectError(error.Failed, machine.recover(false));
    try machine.recover(true);
    try std.testing.expectEqual(Outcome.cancelled, machine.poll().?.outcome);
}

test "S31 DMA stale events, late completion and entry admission" {
    var off: Machine = .{};
    try std.testing.expectError(error.Unavailable, off.start());
    try std.testing.expectError(error.Unavailable, off.cancel());
    try std.testing.expectError(error.Unavailable, off.recover(true));
    try off.deinit();
    for ([_]Phase{ .ready, .active, .draining, .stopping, .fault }) |phase| {
        var machine: Machine = .{ .phase = phase, .generation = 7 };
        if (phase == .ready) {
            machine.reconcile(.{ .eof = true }, false);
            try std.testing.expect(machine.poll() == null);
            _ = try machine.start();
            machine.reconcile(.{ .eof = true, .idle = true, .returned = true }, true);
            try std.testing.expectEqual(Outcome.timeout, machine.poll().?.outcome);
        } else {
            if (phase == .fault) {
                try std.testing.expectError(error.Failed, machine.configure());
            } else {
                try std.testing.expectError(error.Busy, machine.configure());
                try std.testing.expectError(error.Busy, machine.start());
                try std.testing.expectError(error.Busy, machine.deinit());
                try std.testing.expectError(error.Busy, machine.recover(true));
            }
        }
    }
}

test "S31 DMA event classes cover every phase" {
    const phases = [_]Phase{ .off, .ready, .active, .draining, .stopping, .fault };
    const cases = [_]struct { snapshot: Snapshot, expected: [6]Phase }{
        .{ .snapshot = .{ .progress = true }, .expected = .{ .off, .ready, .active, .draining, .stopping, .fault } },
        .{ .snapshot = .{ .eof = true }, .expected = .{ .off, .ready, .draining, .draining, .stopping, .fault } },
        .{ .snapshot = .{ .failed = true }, .expected = .{ .off, .fault, .stopping, .stopping, .stopping, .fault } },
        .{ .snapshot = .{ .failed = true, .eof = true }, .expected = .{ .off, .fault, .stopping, .stopping, .stopping, .fault } },
    };
    for (cases) |case| for (phases, case.expected) |phase, expected| {
        var machine: Machine = .{ .phase = phase, .generation = 1, .outcome = switch (phase) {
            .draining => .success,
            .stopping, .fault => .cancelled,
            else => null,
        } };
        machine.reconcile(case.snapshot, false);
        try std.testing.expectEqual(expected, machine.phase);
        try std.testing.expect(machine.terminal == null);
    };
    var machine: Machine = .{};
    try machine.claim();
    _ = try machine.start();
    machine.reconcile(.{ .eof = true, .returned = true }, false);
    try std.testing.expect(machine.poll() == null);
    machine.reconcile(.{ .idle = true, .returned = true }, false);
    _ = machine.poll();
    machine.reconcile(.{ .failed = true }, false);
    try machine.recover(true);
    try std.testing.expect(machine.poll() == null);
}

test "S31 DMA deadlines include wrap, overflow and a stopped time source" {
    try std.testing.expectError(error.InvalidDeadline, Budget.init(0, 0, 1, 40));
    try std.testing.expectError(error.InvalidDeadline, Budget.init(0, 1, 0, 40));
    try std.testing.expectError(error.InvalidDeadline, Budget.init(0, 2, 1, std.math.maxInt(u52)));
    _ = try Budget.init(0, std.math.maxInt(u32), std.math.maxInt(u32), 40);
    const start: u52 = std.math.maxInt(u52) - 10;
    var budget = try Budget.init(start, 1, 3, 40);
    try std.testing.expect(!budget.expired(start));
    try std.testing.expect(!budget.expired(start +% 20));
    try std.testing.expect(budget.expired(start +% 40));
    budget = try Budget.init(123, 100, 2, 40);
    try std.testing.expect(!budget.expired(123));
    try std.testing.expect(!budget.expired(123));
    try std.testing.expect(budget.expired(123));
}

test "S31 paired recovery preserves a ready peer and exactly one terminal" {
    var tx: Machine = .{};
    var rx: Machine = .{};
    var join: Join = .{};
    try tx.claim();
    try rx.claim();
    const generation = try tx.start();
    _ = try rx.start();
    tx.reconcile(.{ .eof = true, .idle = true, .returned = true }, false);
    try rx.cancel();
    rx.failed_stop();
    try std.testing.expect((try join.take(&tx, &rx)) == null);
    try join.prepare_for_recovery(&tx, &rx);
    try std.testing.expect(join.pending());
    try std.testing.expect(tx.terminal == null);
    try rx.recover(true);
    const result = (try join.take(&tx, &rx)).?;
    try std.testing.expectEqual(generation, result.generation);
    try std.testing.expectEqual(Outcome.cancelled, result.outcome);
    try std.testing.expect((try join.take(&tx, &rx)) == null);
    _ = try tx.start();
    tx.reconcile(.{}, true); // unavailable/stalled time cannot publish success
    tx.failed_stop();
    try std.testing.expect(tx.terminal == null);
    try tx.recover(true);
    try std.testing.expectEqual(Outcome.timeout, tx.poll().?.outcome);
}

test "S31 errors after terminal publication retain the loan for recovery" {
    var machine: Machine = .{};
    try machine.claim();
    _ = try machine.start();
    machine.reconcile(.{ .eof = true, .idle = true, .returned = true }, false);
    machine.reconcile(.{ .failed = true }, false);
    try std.testing.expectEqual(Phase.fault, machine.phase);
    try std.testing.expectEqual(Outcome.dma_fault, machine.terminal.?.outcome);
    try machine.recover(true);
    try std.testing.expectEqual(Outcome.dma_fault, machine.poll().?.outcome);
    try std.testing.expect(machine.poll() == null);
}

test "S31 finite-chain boundaries and SRAM rejection on every bus" {
    inline for ([_]Bus{ .ahb, .axi, .lp_ahb }) |bus| {
        const D = descriptor_type(bus);
        const size: usize = if (bus == .axi) 16 else 12;
        const alignment: usize = if (bus == .axi) 8 else 4;
        try std.testing.expectEqual(size, @sizeOf(D));
        try std.testing.expectEqual(alignment, @alignOf(D));
        for ([_]usize{ 1, 4092, 4093, 8185 }) |bytes| {
            var descriptors: [3]D = undefined;
            const count = descriptor_count(bytes);
            _ = try validate(bus, .{ .address = 0x2f000000, .bytes = count * size }, .{ .address = 0x2f001000, .bytes = bytes }, descriptors.len);
            fill(bus, descriptors[0..count], 0x2f000000, 0x2f001000, bytes, .tx);
            var total: usize = 0;
            for (descriptors[0..count], 0..) |descriptor, i| {
                total += (descriptor.control >> 12) & 0xfff;
                try std.testing.expectEqual(i + 1 == count, descriptor.control & (1 << 30) != 0);
                try std.testing.expectEqual(if (i + 1 == count) @as(u32, 0) else 0x2f000000 + @as(u32, @intCast((i + 1) * size)), descriptor.next);
            }
            try std.testing.expectEqual(bytes, total);
            fill(bus, descriptors[0..count], 0x2f000000, 0x2f001000, bytes, .rx);
            for (descriptors[0..count]) |descriptor| try std.testing.expectEqual(0, descriptor.control & 0x7ffff000);
        }
        try std.testing.expectError(error.InvalidMemory, validate(bus, .{ .address = 0x2f000001, .bytes = size }, .{ .address = 0x2f001000, .bytes = 1 }, 1));
        for ([_]usize{ 0, 0x2e000000, 0x2f080000, 0x40000000, 0x48000000, 0x70000000 }) |address|
            try std.testing.expectError(error.InvalidMemory, validate_region(.{ .address = address, .bytes = 1 }, 1));
        try std.testing.expectError(error.InvalidMemory, validate_region(.{ .address = 0x2f07ffff, .bytes = 2 }, 1));
        var selectors: Selectors = .{};
        var handles: [16]u8 = @splat(0);
        var count: usize = 0;
        for (&handles) |*handle| {
            const selector = selectors.claim(handle, memory_selector_mask(bus)) catch break;
            try std.testing.expect(memory_selector_mask(bus) & (@as(u16, 1) << selector) != 0);
            count += 1;
        }
        try std.testing.expectEqual(@as(usize, @popCount(memory_selector_mask(bus))), count);
    }
    // Four-byte alignment alone is insufficient for an AXI descriptor.
    try std.testing.expectError(error.InvalidMemory, validate(.axi, .{ .address = 0x2f000004, .bytes = 16 }, .{ .address = 0x2f001000, .bytes = 1 }, 1));
}

test "S31 attachment map rejects wrong bus or direction before register access" {
    for (std.meta.tags(Trigger)) |trigger| {
        const expected_bus = attachment_bus(trigger);
        for (std.meta.tags(Direction)) |direction| {
            const attachment: Attachment = .{ .trigger = trigger, .direction = direction };
            for (std.meta.tags(Bus)) |bus| {
                if (bus != expected_bus) {
                    try std.testing.expectError(error.WrongBus, attachment_selector(bus, direction, attachment));
                } else if (trigger == .adc and direction == .tx) {
                    try std.testing.expectError(error.WrongDirection, attachment_selector(bus, direction, attachment));
                } else {
                    const selector = try attachment_selector(bus, direction, attachment);
                    try std.testing.expect(memory_selector_mask(bus) & (@as(u16, 1) << selector) == 0);
                    try std.testing.expectError(error.WrongDirection, attachment_selector(bus, if (direction == .tx) .rx else .tx, attachment));
                }
            }
        }
    }
    try std.testing.expectEqual(1, try attachment_selector(.axi, .tx, .{ .trigger = .spi2, .direction = .tx }));
    try std.testing.expectEqual(2, try attachment_selector(.axi, .rx, .{ .trigger = .spi3, .direction = .rx }));
    try std.testing.expectEqual(0, try attachment_selector(.lp_ahb, .rx, .{ .trigger = .adc, .direction = .rx }));
    var routes: Routes = .{};
    var tx: u8 = 0;
    var rx: u8 = 0;
    var other: u8 = 0;
    try routes.attach(&tx, 1, .tx);
    try routes.attach(&rx, 1, .rx);
    try std.testing.expectError(error.Busy, routes.attach(&other, 1, .tx));
    try routes.attach(&tx, 2, .tx);
    try std.testing.expect(routes.owners[1][@backingInt(Direction.tx)] == null);
    try std.testing.expect(routes.owners[1][@backingInt(Direction.rx)] == @as(*anyopaque, &rx));
    try routes.attach(&other, 1, .tx);
    routes.release(&tx);
    try std.testing.expect(routes.owners[2][@backingInt(Direction.tx)] == null);
    try std.testing.expect(routes.owners[1][@backingInt(Direction.tx)] == @as(*anyopaque, &other));
}

test "S31 register events distinguish progress, final EOF and every error bit" {
    for ([_]Bus{ .ahb, .axi, .lp_ahb }) |bus| {
        const tx_progress = interrupt_snapshot(bus, .tx, 2);
        try std.testing.expect(tx_progress.progress and !tx_progress.eof and !tx_progress.failed);
        const tx_end = interrupt_snapshot(bus, .tx, 8);
        try std.testing.expect(!tx_end.progress and tx_end.eof and !tx_end.failed);
        const rx_end = interrupt_snapshot(bus, .rx, 2);
        try std.testing.expect(!rx_end.progress and rx_end.eof and !rx_end.failed);
        for ([_]Direction{ .tx, .rx }) |direction| {
            const first_error: u5 = 2;
            const last_error: u5 = if (bus == .axi) (if (direction == .tx) 9 else 10) else (if (direction == .tx) 6 else 7);
            for (first_error..@as(usize, last_error) + 1) |bit| {
                if (direction == .tx and bit == 3) continue; // total EOF
                const snapshot = interrupt_snapshot(bus, direction, @as(u32, 1) << @as(u5, @intCast(bit)));
                try std.testing.expect(snapshot.failed);
            }
            const ignored = interrupt_snapshot(bus, direction, 1 << 31);
            try std.testing.expect(!ignored.progress and !ignored.eof and !ignored.failed);
        }
    }
}
