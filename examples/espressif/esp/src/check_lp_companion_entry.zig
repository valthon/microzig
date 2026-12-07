//! Check vector routing, the IRQ stack handoff and the PMU sleep-request window.
const std = @import("std");
const elf = std.elf;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 2 and (args.len != 3 or !std.mem.eql(u8, args[2], "--check-injected-trap")))
        return error.ExpectedElfPath;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .limited(16 * 1024 * 1024));
    var reader = std.Io.Reader.fixed(bytes);
    const header = try elf.Header.read(&reader);
    if (header.is_64 or header.endian != .little or header.machine != .RISCV) return error.ExpectedRiscv32Elf;

    const irq = try find_code(header, bytes, "lp_companion_irq");
    const trap = try find_code(header, bytes, "lp_trap");
    if (args.len == 3) {
        const injected_trap = try find_code(header, bytes, "lp_bench_illegal");
        // The faulted stop fixture must record an intentional illegal write
        // to read-only mvendorid. Check the encoding at the linked symbol.
        if (injected_trap.bytes.len < 4 or word(injected_trap.bytes[0..4]) != 0xf1101073)
            return error.InvalidInjectedTrap;
    }
    try check_entry(trap.bytes, .sync_fault);
    try check_irq(irq.bytes);
    const reset = try find_code(header, bytes, "_start");
    // The uncompressed reset jump precedes the descriptor. Bit 2 of
    // descriptor byte 7 opts into PMU sleep.
    if (reset.bytes.len < 12) return error.ShortCompanionDescriptor;
    if (reset.bytes[4 + 7] & (1 << 2) != 0) {
        const request = try find_code(header, bytes, "lp_companion_request_sleep");
        try check_sleep_request(request.bytes);
    }

    var sections = header.iterateSectionHeadersBuffer(bytes);
    sections.index = header.shstrndx;
    const names = section_bytes(bytes, (try sections.next()) orelse return error.MissingStringTable);
    sections.index = 0;
    const vectors = while (try sections.next()) |section| {
        if (std.mem.eql(u8, std.mem.sliceTo(names[section.sh_name..], 0), ".vectors")) break section;
    } else return error.MissingVectors;
    const vector_bytes = section_bytes(bytes, vectors);
    if (vector_bytes.len != 128) return error.WrongVectorTableSize;
    for ([_]u32{ 0, 30 }, [_]u32{ trap.address, irq.address }) |index, target| {
        const offset = 4 * index;
        const jump = word(vector_bytes[offset..][0..4]);
        // JAL x0, with a signed J-type immediate.
        if (jump & 0xfff != 0x06f) return error.ExpectedVectorJump;
        const displacement: i21 = @bitCast(@as(u21, @truncate(
            (jump >> 31) << 20 | ((jump >> 12) & 0xff) << 12 |
                ((jump >> 20) & 1) << 11 | ((jump >> 21) & 0x3ff) << 1,
        )));
        if (@as(u32, @intCast(vectors.sh_addr)) + offset +% @as(u32, @bitCast(@as(i32, displacement))) != target)
            return error.WrongVectorTarget;
    }
}

fn check_sleep_request(code: []const u8) !void {
    const expected = [_]u32{
        0x30047073, // csrci mstatus, 8
        0x600b02b7, // lui t0, 0x600b0
        0x1802a303, // lw t1, 0x180(t0)  (LP_CPU_PWR1)
        0x800003b7, // lui t2, 0x80000  (SLEEP_REQ)
        0x00736333, // or t1, t1, t2
        0x1862a023, // sw t1, 0x180(t0)
        0x0ff0000f, // fence iorw, iorw
        0x00008067, // ret
    };
    if (code.len < 4 * expected.len) return error.ShortSleepRequest;
    for (expected, 0..) |insn, index| {
        const actual = word(code[index * 4 ..][0..4]);
        if (insn != actual) {
            std.log.err("LP sleep request instruction {d} must be 0x{x}, found 0x{x}", .{ index + 1, insn, actual });
            return error.InvalidSleepRequest;
        }
    }
}

fn check_irq(code: []const u8) !void {
    // These instructions are uncompressed in the firmware so the check is
    // independent of assembler compression and final symbol placement.
    const handoff = [_]u32{
        0x34011173, // csrrw sp, mscratch, sp
        0xfa512a23, // sw t0, -76(sp)
        0x340112f3, // csrrw t0, mscratch, sp
        0xfb010113, // addi sp, sp, -80
        0x04512023, // sw t0, 64(sp)
    };
    if (code.len < 4 * (handoff.len + 2)) return error.ShortIrqEntry;
    for (handoff, 0..) |expected, index| {
        if (word(code[4 * index ..][0..4]) != expected) {
            std.log.err("IRQ handoff instruction {d} must be 0x{x}, found 0x{x}", .{ index + 1, expected, word(code[4 * index ..][0..4]) });
            return error.InvalidIrqStackHandoff;
        }
    }
    try check_entry(code[4 * handoff.len ..], .irq);
}

fn check_entry(code: []const u8, entry: enum { sync_fault, irq }) !void {
    var offset: usize = 0;
    var previous: ?u32 = null;
    while (offset < code.len) {
        if (code[offset] & 3 != 3) {
            if (code.len - offset < 2) return error.TruncatedInstruction;
            offset += 2;
            previous = null;
            continue;
        }
        if (code.len - offset < 4) return error.TruncatedInstruction;
        const insn = word(code[offset..][0..4]);
        if (entry == .irq and insn == 0x30200073) { // mret
            if (previous != 0x04012103) return error.InvalidIrqStackReturn; // lw sp, 64(sp)
            // The naked IRQ asm ends at mret. Zig can append unreachable code.
            return;
        }
        previous = insn;
        offset += 4;
        if (insn & 0xfff0007f != 0x34000073) continue;
        const operation = (insn >> 12) & 7;
        const source = (insn >> 15) & 31;
        if (operation == 0 or (operation & 3 != 1 and source == 0)) continue;
        if (entry == .sync_fault and insn == 0x34011073) continue; // csrw mscratch, sp
        std.log.err("unexpected mscratch write 0x{x} at entry offset 0x{x}", .{ insn, offset - 4 });
        return error.UnexpectedScratchWrite;
    }
    if (entry == .irq) return error.InvalidIrqStackReturn;
}

test "IRQ return permits an unreachable suffix and requires an adjacent stack restore" {
    const restore = "\x03\x21\x01\x04"; // lw sp, 64(sp)
    const mret = "\x73\x00\x20\x30";
    const nop = "\x01\x00"; // c.nop
    try check_entry(nop ++ restore ++ mret, .irq);
    try check_entry(nop ++ restore ++ mret ++ "\x00\x00", .irq); // c.unimp
    try std.testing.expectError(error.InvalidIrqStackReturn, check_entry(restore ++ nop ++ mret, .irq));
    try std.testing.expectError(error.InvalidIrqStackReturn, check_entry(restore, .irq));
}

const Code = struct { address: u32, bytes: []const u8 };

fn find_code(header: elf.Header, bytes: []const u8, name: []const u8) !Code {
    var sections = header.iterateSectionHeadersBuffer(bytes);
    while (try sections.next()) |section| {
        if (section.sh_type != elf.SHT_SYMTAB) continue;
        var lookup = header.iterateSectionHeadersBuffer(bytes);
        lookup.index = section.sh_link;
        const names = section_bytes(bytes, (try lookup.next()) orelse return error.MissingStringTable);
        var symbols = std.Io.Reader.fixed(section_bytes(bytes, section));
        while (symbols.seek < symbols.end) {
            const symbol = try symbols.takeStruct(elf.Elf32.Sym, .little);
            if (!std.mem.eql(u8, std.mem.sliceTo(names[symbol.name..], 0), name)) continue;
            lookup.index = symbol.shndx;
            const text = (try lookup.next()) orelse return error.MissingCodeSection;
            const offset = symbol.value - text.sh_addr;
            return .{ .address = symbol.value, .bytes = section_bytes(bytes, text)[@intCast(offset)..][0..symbol.size] };
        }
    }
    std.log.err("missing ELF symbol {s}", .{name});
    return error.MissingCodeSymbol;
}

fn section_bytes(bytes: []const u8, section: elf.Elf64_Shdr) []const u8 {
    return bytes[@intCast(section.sh_offset)..][0..@intCast(section.sh_size)];
}

fn word(bytes: *const [4]u8) u32 {
    return std.mem.readInt(u32, bytes, .little);
}
