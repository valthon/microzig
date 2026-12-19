//! Machine-mode CLIC shared by ESP HP cores. See docs/design/esp-clic.md.
const std = @import("std");

pub const Priority = enum(u3) { zero = 0, lowest = 1, highest = 7, _ };
pub const ThresholdAccess = enum { csr, mmio };

pub fn encode_level(level: u3) u8 {
    return (@as(u8, level) << 5) | 0x1f;
}

pub fn encode_threshold(priority: Priority) u8 {
    return encode_level(@backingInt(priority) -| 1);
}

pub fn decode_threshold(byte: u8) Priority {
    const level: u3 = @intCast(byte >> 5);
    return if (level == 0) .zero else @fromBackingInt(level +| 1);
}

pub fn matrix_line(slot: u5) u6 {
    return @as(u6, slot) + 16;
}

pub fn decode_slot(line: u6, parked: u6) ?u5 {
    if (line <= 16 or line > 47 or line == parked) return null;
    return @intCast(line - 16);
}

pub fn cause_line(mcause: u32) u12 {
    return @truncate(mcause);
}

pub fn Controller(comptime microzig: type, comptime cpu: type, comptime chip: type) type {
    const regs = microzig.chip.peripherals.CLIC;
    const Line = extern struct {
        ip: @FieldType(@TypeOf(regs.*), "INT_IP0"),
        ie: @FieldType(@TypeOf(regs.*), "INT_IE0"),
        attr: @FieldType(@TypeOf(regs.*), "INT_ATTR0"),
        ctl: @FieldType(@TypeOf(regs.*), "INT_CTL0"),
    };
    const lines: *volatile [48]Line = @ptrCast(&regs.INT_IP0);
    comptime {
        const Layout = @TypeOf(regs.*);
        std.debug.assert(@sizeOf(Line) == 4);
        std.debug.assert(@offsetOf(Layout, "INT_CTL47") - @offsetOf(Layout, "INT_IP0") == 191);
    }
    const mintthresh = cpu.csr.Csr(0x347, u32);
    const mintstatus = cpu.csr.Csr(if (chip.threshold_access == .csr) 0xfb1 else 0x346, u32);
    const Interrupt = cpu.Interrupt;

    return struct {
        fn require_peripheral(int: Interrupt) void {
            if (line_for(int) == chip.parked_line) @panic("CLIC interrupt line is reserved for unmapped sources");
        }

        fn line_for(int: Interrupt) u6 {
            return matrix_line(@backingInt(int));
        }

        pub fn init() void {
            const config = if (@hasDecl(chip, "level_config")) chip.level_config() else &regs.INT_CONFIG;
            config.modify(.{ .MNLBITS = 3 });
            if (config.read().MNLBITS != 3) {
                if (cpu.is_s31 and microzig.config.has_hal and microzig.options.hal.multicore.enable and chip.core_id() == 1)
                    microzig.hal.system.multicore.secondary_fault(.protection);
                @panic("CLIC MNLBITS failed to latch");
            }
            for (0..lines.len) |line| {
                lines[line].ie.write(.{ .INT_IE = 0 });
                lines[line].ctl.write_raw(encode_level(if (line <= 16 or line == chip.parked_line) 0 else 1));
                if (line >= 16) lines[line].attr.write(.{ .SHV = 1, .TRIG = 0, .MODE = 3 });
            }
        }

        pub fn is_enabled(int: Interrupt) bool {
            return lines[line_for(int)].ie.read().INT_IE != 0;
        }

        pub fn enable(int: Interrupt) void {
            require_peripheral(int);
            lines[line_for(int)].ie.write(.{ .INT_IE = 1 });
        }

        pub fn disable(int: Interrupt) void {
            lines[line_for(int)].ie.write(.{ .INT_IE = 0 });
        }

        pub fn is_pending(int: Interrupt) bool {
            return lines[line_for(int)].ip.read().INT_IP != 0;
        }

        pub fn clear_pending(int: Interrupt) void {
            lines[line_for(int)].ip.write(.{ .INT_IP = 0 });
        }

        pub fn set_priority(int: Interrupt, priority: Priority) void {
            require_peripheral(int);
            lines[line_for(int)].ctl.write_raw(encode_level(@backingInt(priority)));
        }

        pub fn get_priority(int: Interrupt) Priority {
            return @fromBackingInt(lines[line_for(int)].ctl.read().CTL);
        }

        pub fn set_priority_threshold(priority: Priority) void {
            const byte = encode_threshold(priority);
            switch (chip.threshold_access) {
                .csr => mintthresh.write_raw(byte),
                .mmio => {
                    const cs = microzig.interrupt.enter_critical_section();
                    defer cs.leave();
                    regs.INT_THRESH.write(.{ .CPU_INT_THRESH = byte });
                },
            }
        }

        pub fn get_priority_threshold() Priority {
            return decode_threshold(switch (chip.threshold_access) {
                .csr => @truncate(mintthresh.read_raw()),
                .mmio => regs.INT_THRESH.read().CPU_INT_THRESH,
            });
        }

        pub fn set_type(int: Interrupt, typ: cpu.interrupt.Type) void {
            require_peripheral(int);
            if (typ == .edge) @panic("CLIC edge interrupts are not supported");
            lines[line_for(int)].attr.write(.{ .SHV = 1, .TRIG = 0, .MODE = 3 });
        }

        pub fn get_type(int: Interrupt) cpu.interrupt.Type {
            return if (lines[line_for(int)].attr.read().TRIG & 1 == 0) .level else .edge;
        }

        pub fn map(source: chip.Source, maybe_int: ?Interrupt) void {
            if (maybe_int) |int| require_peripheral(int);
            const line = if (maybe_int) |int| line_for(int) else chip.parked_line;
            const reg = chip.source_map(source);
            if (@hasField(@TypeOf(reg.read()), "PASS_LEVEL")) {
                reg.write(.{ .MAP = line, .PASS_LEVEL = 0 });
            } else {
                const cs = microzig.interrupt.enter_critical_section();
                defer cs.leave();
                reg.modify(.{ .MAP = line });
            }
        }

        pub fn get_mapped_interrupt(source: chip.Source) ?Interrupt {
            const slot = decode_slot(chip.source_map(source).read().MAP, chip.parked_line) orelse return null;
            return @fromBackingInt(slot);
        }

        pub fn current_level() u3 {
            return @truncate(mintstatus.read_raw() >> 29);
        }

        pub fn dispatch_masked() bool {
            return !cpu.interrupt.globally_enabled() or current_level() != 0 or get_priority_threshold() != .zero;
        }
    };
}

// The stub allocates this immediately below the caller-saved GPR frame.
pub const TrapContext = extern struct {
    mepc: u32,
    mcause: u32,
    mtval: u32,
    mstatus: u32,
    fp_context: [21]u32,
    line: u32,
    padding: [8]u8,

    pub fn is_interrupt(self: *const TrapContext) bool {
        return self.mcause >> 31 != 0;
    }
};

comptime {
    std.debug.assert(@sizeOf(TrapContext) == 112);
    std.debug.assert(@offsetOf(TrapContext, "line") == 100);
}

pub const stub_alignment = ".balign 64\n";
pub const save_trap_context =
    \\    addi sp, sp, -112
    \\    csrr t0, mepc
    \\    sw t0, 0(sp)
    \\    csrr t0, mcause
    \\    sw t0, 4(sp)
    \\    slli t1, t0, 20
    \\    srli t1, t1, 20
    \\    sw t1, 100(sp)
    \\    csrr t0, mtval
    \\    sw t0, 8(sp)
    \\    csrr t0, mstatus
    \\    sw t0, 12(sp)
    \\    li t1, 0x6000
    \\    and t0, t0, t1
    \\    beqz t0, 3f
    \\
++ fp_context("fsw", "sw") ++
    \\3:
    \\
;

pub const restore_trap_context =
    \\    lw t0, 12(sp)
    \\    li t1, 0x6000
    \\    and t0, t0, t1
    \\    beqz t0, 4f
    \\
++ fp_context("flw", "lw") ++
    \\4:
    \\    lw t0, 4(sp)
    \\    bgez t0, 5f       # C exceptions may change mepc directly, as on PLIC.
    \\    lw t1, 0(sp)
    \\    csrw mepc, t1
    \\5:
    \\    lw t1, 8(sp)
    \\    csrw mtval, t1
    \\    csrw mcause, t0
    \\    lw t0, 12(sp)
    \\    csrw mstatus, t0
    \\    addi sp, sp, 112
    \\
;

fn fp_context(comptime instruction: []const u8, comptime word_instruction: []const u8) []const u8 {
    const regs = [_][]const u8{
        "ft0", "ft1", "ft2",  "ft3",  "ft4", "ft5", "ft6", "ft7",
        "fa0", "fa1", "fa2",  "fa3",  "fa4", "fa5", "fa6", "fa7",
        "ft8", "ft9", "ft10", "ft11",
    };
    var assembly: []const u8 = "";
    for (regs, 0..) |reg, i| {
        assembly = assembly ++ std.fmt.comptimePrint("    {s} {s}, {d}(sp)\n", .{ instruction, reg, 16 + i * 4 });
    }
    const fcsr_offset = 16 + regs.len * 4;
    const word = std.fmt.comptimePrint("    {s} t0, {d}(sp)\n", .{ word_instruction, fcsr_offset });
    return assembly ++ if (std.mem.eql(u8, instruction, "fsw"))
        "    csrr t0, fcsr\n" ++ word
    else
        word ++ "    csrw fcsr, t0\n";
}

test "CLIC level and inclusive threshold encoding" {
    for (0..8) |value| {
        const priority: Priority = @fromBackingInt(@as(u3, @intCast(value)));
        try std.testing.expectEqual(@as(u8, @intCast(value * 32 + 31)), encode_level(@backingInt(priority)));
        try std.testing.expectEqual(if (value < 2) .zero else priority, decode_threshold(encode_threshold(priority)));
    }
    try std.testing.expectEqual(@as(u8, 0xdf), encode_threshold(.highest));
}

test "CLIC slot mapping, parking and trap metadata masking" {
    for (1..32) |value| {
        const slot: u5 = @intCast(value);
        const line = matrix_line(slot);
        try std.testing.expectEqual(@as(u6, @intCast(16 + value)), line);
        try std.testing.expectEqual(if (slot == 6) null else @as(?u5, slot), decode_slot(line, 22));
    }
    try std.testing.expectEqual(null, decode_slot(16, 22));
    try std.testing.expectEqual(null, decode_slot(48, 22));
    try std.testing.expectEqual(@as(u12, 0xa2f), cause_line(0xf0d2_0a2f));
}
