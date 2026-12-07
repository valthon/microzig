//! Shared ESP32-C6 LP companion descriptor and retained record rules.
const std = @import("std");

pub const Descriptor = struct {
    inputs: u8 = 0,
    outputs: u8 = 0,
    pull_up: u8 = 0,
    pull_down: u8 = 0,
    rising: u8 = 0,
    falling: u8 = 0,
    ext1: u8 = 0,
    uart: ?Uart = null,
    i2c: bool = false,
    target1: bool = false,
    pmu_sleep: bool = false,
    debug_pmu_sleep: bool = false,

    pub const Uart = struct {
        baud: u32 = 9600,
        match: ?[3]u8 = null,
        fault_output: bool = false,
    };

    // TRM Table 7.13-1: UART uses GPIO4/5 and I2C uses GPIO6/7.
    pub fn peripheral_pads(self: Descriptor) u8 {
        return @as(u8, if (self.uart != null) 0x30 else 0) |
            @as(u8, if (self.i2c) 0xc0 else 0);
    }

    pub fn lp_pads(self: Descriptor) u8 {
        return self.inputs | self.outputs | self.peripheral_pads();
    }

    pub fn invalid_reason(self: Descriptor) ?[]const u8 {
        if (self.inputs & self.outputs != 0 or
            (self.inputs | self.outputs) & self.peripheral_pads() != 0 or
            self.ext1 & self.lp_pads() != 0)
            return "ESP32-C6 LP companion pads overlap";
        if ((self.pull_up | self.pull_down | self.rising | self.falling) & ~self.inputs != 0 or
            self.pull_up & self.pull_down != 0)
            return "ESP32-C6 LP companion pulls and edges require declared inputs";
        if (self.pmu_sleep and self.ext1 != 0)
            return "ESP32-C6 LP companion PMU sleep cannot be combined with EXT1";
        if (self.debug_pmu_sleep and (!self.pmu_sleep or self.target1 or self.uart != null or self.rising | self.falling != 0))
            return "ESP32-C6 LP companion debug PMU sleep requires a kick-only PMU profile";
        if (self.i2c and !self.target1)
            return "ESP32-C6 LP companion I2C requires target 1";
        if (self.uart) |uart| {
            if (uart.baud == 0) return "ESP32-C6 LP companion UART requires nonzero baud";
            if (uart.match != null and !self.target1)
                return "ESP32-C6 LP companion UART match requires target 1";
        }
        return null;
    }

    pub fn validate(comptime self: Descriptor) void {
        if (comptime self.invalid_reason()) |reason| @compileError(reason);
    }

    pub const encoded_len = 16;

    /// Canonical little-endian encoding, independent of padding or optional layout.
    pub fn encode(self: Descriptor) [encoded_len]u8 {
        var bytes: [encoded_len]u8 = .{
            self.inputs, self.outputs, self.pull_up, self.pull_down,
            self.rising, self.falling, self.ext1,    0,
            0,           0,            0,            0,
            0,           0,            0,            0,
        };
        const flags = packed struct(u8) {
            i2c: bool,
            target1: bool,
            pmu_sleep: bool,
            debug_pmu_sleep: bool,
            uart: bool,
            match: bool,
            fault_output: bool,
            reserved: u1 = 0,
        };
        bytes[7] = @bitCast(flags{
            .i2c = self.i2c,
            .target1 = self.target1,
            .pmu_sleep = self.pmu_sleep,
            .debug_pmu_sleep = self.debug_pmu_sleep,
            .uart = self.uart != null,
            .match = if (self.uart) |uart| uart.match != null else false,
            .fault_output = if (self.uart) |uart| uart.fault_output else false,
        });
        if (self.uart) |uart| {
            std.mem.writeInt(u32, bytes[8..12], uart.baud, .little);
            if (uart.match) |pattern| bytes[12..15].* = pattern;
        }
        return bytes;
    }
};

// ESP-IDF v6.1.1 efuse_reg.h:720–729 and efuse_ll.h.
pub fn is_revision_zero(raw: u32) bool {
    return ((raw >> 22) & 3) == 0 and ((raw >> 18) & 15) == 0;
}

pub fn validate_peripheral_revision(descriptor: Descriptor, raw: u32) error{UnsupportedClock}!void {
    if ((descriptor.uart != null or descriptor.i2c) and is_revision_zero(raw)) return error.UnsupportedClock;
}

pub const magic: u32 = 0x4c504336;
pub const version: u32 = 2;
pub const address = 0x5000_3f00;
pub const sram_base = 0x5000_0000;
pub const image_limit = 0x3700; // Linker reserves both companion stacks above this.
const descriptor_offset = 0x84;
const bss_end_offset = descriptor_offset + Descriptor.encoded_len;

pub fn valid_image(image: []const u8, descriptor: Descriptor) bool {
    if (image.len < bss_end_offset + 4 or image.len > image_limit) return false;
    if (!std.mem.eql(u8, image[descriptor_offset..bss_end_offset], &descriptor.encode())) return false;
    const bss_end = std.mem.readInt(u32, image[bss_end_offset..][0..4], .little);
    return bss_end % 4 == 0 and bss_end >= sram_base + image.len and bss_end <= sram_base + image_limit;
}

pub const Header = extern struct {
    magic: u32,
    version: u32,
    crc: u32,
    consumed: u32,
};
pub const FaultKind = enum(u32) { trap = 1, panic = 2, unhandled_irq = 3, unowned_source = 4 };
pub const FaultRecord = extern struct {
    state: u32,
    kind: u32,
    mepc: u32,
    mcause: u32,
    mtval: u32,
    sources: u32,
};
pub const FaultState = enum(u32) { empty, capturing, committed };
pub const Layout = extern struct {
    input: u32,
    sequence: u32,
    payload: [4]u32,
    header: Header,
    fault: FaultRecord,
};

comptime {
    if (@offsetOf(Layout, "header") != 0x18 or @offsetOf(Layout, "fault") != 0x28 or
        @sizeOf(Layout) != 0x40 or @alignOf(Layout) != 4)
        @compileError("ESP32-C6 retained LP ABI layout changed");
}

pub fn image_crc(image: []const u8, descriptor: Descriptor) u32 {
    var crc = std.hash.Crc32.init();
    crc.update(image);
    crc.update(&descriptor.encode());
    return crc.final();
}

pub const Boot = enum { cold, attach, deep_attach, unknown };

pub fn is_cold_reset(reset: u5, revision_zero: bool) bool {
    // TRM Table 8.1-1; RES-7080 makes v0.0 watchdog evidence ambiguous.
    return switch (reset) {
        0x01, 0x0f => true,
        0x10, 0x12 => !revision_zero,
        else => false,
    };
}

pub fn classify(reset: u5, revision_zero: bool, header: Header, expected_crc: u32) Boot {
    if (is_cold_reset(reset, revision_zero)) return .cold;
    // On v0.0 an RTC watchdog reset can report any cause (RES-7080), and a
    // system reset keeps LP SRAM but resets the LP CPU (TRM v1.2 §8.1.1), so
    // neither the cause nor the header proves the image is still running.
    if (revision_zero) return .unknown;
    if (header.magic != magic or header.version != version or header.crc != expected_crc)
        return .unknown;
    return if (reset == 0x05) .deep_attach else .attach;
}

pub const ResultAction = enum { wait, clear, consume };

pub fn result_action(latch: bool, sequence: u32, consumed: u32) ResultAction {
    if (!latch) return .wait;
    return if (sequence == 0 or sequence == consumed) .clear else .consume;
}

pub fn next_sequence(latch: bool, sequence: u32, consumed: u32) ?u32 {
    if (latch or sequence != consumed) return null;
    const next = sequence +% 1;
    return if (next == 0) 1 else next;
}

pub fn coherent_count(first_high: u16, low: u32, last_high: u16) ?u48 {
    if (first_high != last_high) return null;
    return (@as(u48, first_high) << 32) | low;
}

pub fn count_advanced(before: u48, after: u48) bool {
    const delta = after -% before;
    return delta != 0 and delta < (@as(u48, 1) << 47);
}

pub const software_wake: u32 = 1 << 11;
pub const trap_wake: u32 = 1 << 12;

// IDF v6.1.1 lp_aon_ll.h:75–105. Bit zero belongs to the ROM.
pub fn encode_store9(live: u32) u32 {
    return (live << 1) | 1;
}

pub const Cause = struct {
    raw: u32,
    ext1: bool,
    gpio: bool,
    timer: bool,
    uart0: bool,
    uart1: bool,
    software: bool,
    trap: bool,
    bit31_unknown: bool,
    gpio_pins: u8,
};

pub fn decode(boot: Boot, before: u32, after: u32, store9: u32, outstanding: bool, pmu_sleep: bool, pins: u8) Cause {
    const deep = boot == .deep_attach;
    const raw = if (deep) before | after | (if (outstanding and pmu_sleep) store9 >> 1 else 0) else 0;
    return .{
        .raw = raw,
        .ext1 = raw & (1 << 1) != 0,
        .gpio = raw & (1 << 2) != 0,
        .timer = raw & (1 << 4) != 0,
        .uart0 = raw & (1 << 6) != 0,
        .uart1 = raw & (1 << 7) != 0,
        .software = raw & software_wake != 0,
        .trap = raw & trap_wake != 0,
        .bit31_unknown = deep and pmu_sleep and raw & (1 << 31) == 0,
        .gpio_pins = if (raw & (1 << 1) != 0) pins else 0,
    };
}

test "normalized descriptor rejects overlapping or unserviceable resources" {
    const d: Descriptor = .{ .inputs = 4, .rising = 4, .ext1 = 8, .target1 = true, .uart = .{ .match = .{ 'l', 'p', '!' } } };
    comptime d.validate();
    try std.testing.expectEqual(@as(u8, 0x34), d.lp_pads());
    try std.testing.expectEqualStrings("lp!", d.encode()[12..15]);
    try std.testing.expect((Descriptor{ .inputs = 0x10, .uart = .{} }).invalid_reason() != null);
    try std.testing.expect((Descriptor{ .ext1 = 8, .pmu_sleep = true }).invalid_reason() != null);
    try std.testing.expect((Descriptor{ .i2c = true }).invalid_reason() != null);
    try std.testing.expect(image_crc("image", d) != image_crc("image", .{}));
}

test "paired image validates its normalized descriptor and BSS limit" {
    const d: Descriptor = .{ .target1 = true };
    var image: [bss_end_offset + 8]u8 = @splat(0);
    image[descriptor_offset..bss_end_offset].* = d.encode();
    std.mem.writeInt(u32, image[bss_end_offset..][0..4], sram_base + image.len, .little);
    try std.testing.expect(valid_image(&image, d));
    try std.testing.expect(!valid_image(&image, .{}));
    try std.testing.expect(!valid_image(image[0..bss_end_offset], d));
    std.mem.writeInt(u32, image[bss_end_offset..][0..4], sram_base + image_limit + 4, .little);
    try std.testing.expect(!valid_image(&image, d));
}

test "cold reset wins and unpublished or mismatched images stay unknown" {
    var header: Header = .{ .magic = magic, .version = version, .crc = 4, .consumed = 0 };
    try std.testing.expectEqual(Boot.cold, classify(1, true, header, 4));
    try std.testing.expectEqual(Boot.cold, classify(1, false, header, 4));
    try std.testing.expectEqual(Boot.cold, classify(0x10, false, header, 4));
    try std.testing.expectEqual(Boot.unknown, classify(0x10, true, header, 4));
    try std.testing.expectEqual(Boot.unknown, classify(3, true, header, 4));
    try std.testing.expectEqual(Boot.unknown, classify(5, true, header, 4));
    try std.testing.expectEqual(Boot.attach, classify(3, false, header, 4));
    // TRM v1.2 Table 8.1-1 and §8.1.3: RWDT core reset retains LP.
    try std.testing.expectEqual(Boot.attach, classify(0x09, false, header, 4));
    try std.testing.expectEqual(Boot.unknown, classify(0x09, false, header, 5));
    try std.testing.expectEqual(Boot.deep_attach, classify(5, false, header, 4));
    try std.testing.expectEqual(Boot.unknown, classify(5, false, header, 5));
    header.magic = 0;
    try std.testing.expectEqual(Boot.unknown, classify(0x09, false, header, 4));
    try std.testing.expectEqual(Boot.unknown, classify(3, false, header, 4));
}

test "record waits for the doorbell and producer waits for both acknowledgements" {
    try std.testing.expectEqual(ResultAction.wait, result_action(false, 1, 0));
    try std.testing.expectEqual(ResultAction.consume, result_action(true, 1, 0));
    try std.testing.expectEqual(ResultAction.clear, result_action(true, 1, 1));
    try std.testing.expectEqual(null, next_sequence(true, 1, 1));
    try std.testing.expectEqual(null, next_sequence(false, 1, 0));
    try std.testing.expectEqual(@as(?u32, 1), next_sequence(false, 0xffffffff, 0xffffffff));
}

test "STORE9 backup is attributed only to the outstanding matched deep result" {
    const saved = encode_store9(software_wake | (1 << 31));
    try std.testing.expectEqual(@as(u32, 0x1001), saved);
    const backup_only = decode(.deep_attach, 0, 0, saved, true, true, 0);
    try std.testing.expectEqual(software_wake, backup_only.raw);
    try std.testing.expect(backup_only.software and backup_only.bit31_unknown);
    const pmu = decode(.deep_attach, 0, trap_wake, saved, true, true, 0xff);
    try std.testing.expect(pmu.software and pmu.trap and pmu.bit31_unknown);
    try std.testing.expectEqual(@as(u8, 0), pmu.gpio_pins);
    try std.testing.expect(!decode(.deep_attach, 0, 0, saved, false, true, 0).software);
    try std.testing.expectEqual(@as(u32, 0), decode(.deep_attach, 0, 0, saved, true, false, 0).raw);
    // The backup can coexist with live bit 11. Both describe the same
    // software wake, while an independent HP timer remains a separate bit.
    try std.testing.expectEqual(software_wake, decode(.deep_attach, software_wake, 0, saved, true, true, 0).raw);
    try std.testing.expect(decode(.deep_attach, software_wake, 1 << 4, saved, true, true, 0).timer);
    try std.testing.expectEqual(@as(u32, 0), decode(.unknown, trap_wake, software_wake, saved, true, true, 0).raw);
    const live = decode(.deep_attach, (1 << 31) | 2, 1 << 4, 0, false, false, 8);
    try std.testing.expect(live.ext1 and live.timer and !live.bit31_unknown);
    try std.testing.expectEqual(@as(u8, 8), live.gpio_pins);
}

test "RTC capture discards a competing low-word rollover and requires an advance" {
    try std.testing.expectEqual(null, coherent_count(0x12, 0, 0x13));
    try std.testing.expectEqual(@as(?u48, 0x1300000001), coherent_count(0x13, 1, 0x13));
    try std.testing.expect(!count_advanced(27, 27));
    try std.testing.expect(!count_advanced(27, 26));
    try std.testing.expect(count_advanced(0xffff_ffff_fffe, 1));
}

test "LP UART and I2C refuse wafer revision v0.0" {
    const uart: Descriptor = .{ .uart = .{ .match = .{ 'L', 'P', '!' } }, .target1 = true };
    // The build can validate a known revision. Startup makes the same decision
    // from the actual eFuse word before touching any LP state.
    comptime {
        uart.validate();
        if (validate_peripheral_revision(uart, 0)) |_|
            @compileError("LP UART must refuse wafer revision v0.0")
        else |_| {}
    }
    const unrelated_bits = ~@as(u32, 0x3f << 18);
    try std.testing.expectError(error.UnsupportedClock, validate_peripheral_revision(uart, unrelated_bits));
    try std.testing.expectError(error.UnsupportedClock, validate_peripheral_revision(.{ .i2c = true, .target1 = true }, unrelated_bits));
    try validate_peripheral_revision(uart, unrelated_bits | (1 << 18)); // v0.1
    try validate_peripheral_revision(uart, unrelated_bits | (1 << 22)); // v1.0
    try validate_peripheral_revision(.{}, unrelated_bits);
}

test "RTC high-low-high returns the capture that supplied LOW across competing updates" {
    // BUF0 can change after either read. The capture indices are ordered by
    // trigger time and may repeat if neither core updates the buffer.
    for ([_]u48{ 0x12_ffff_fffe, 0xffff_ffff_fffe }) |start| {
        const captures = [_]u48{ start, start +% 1, start +% 2, start +% 3 };
        for (captures, 0..) |first, i| {
            for (captures[i..], i..) |middle, j| {
                for (captures[j..], j..) |last, k| {
                    const observed = coherent_count(@truncate(first >> 32), @truncate(middle), @truncate(last >> 32));
                    if (i < 2 and k >= 2) {
                        try std.testing.expectEqual(null, observed);
                    } else {
                        try std.testing.expectEqual(@as(?u48, middle), observed);
                        // In the reader a coherent value is only accepted
                        // after an advance from its coherent baseline.
                        for (captures, 0..) |baseline, b|
                            try std.testing.expectEqual(j > b, count_advanced(baseline, observed.?));
                    }
                }
            }
        }
    }
}
