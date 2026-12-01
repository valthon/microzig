//! Check the standalone ReleaseSmall memory exports for calls and tail calls
//! introduced by LLVM loop-idiom lowering. Low-overhead loops, indirect
//! transfers and manipulation of the return address in LR or on the stack
//! are outside this check's scope.

const std = @import("std");
const elf = std.elf;

const exports = [_][]const u8{ "memcpy", "memset", "memmove" };

const Function = struct {
    name: []const u8,
    section: u16,
    start: usize,
    end: usize,
};

const Mapping = struct {
    section: u16,
    offset: usize,
    data: bool,
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    const args = try init.minimal.args.toSlice(gpa);
    if (args.len < 2) return error.MissingObject;
    for (args[1..]) |path| {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, path, gpa, .limited(1024 * 1024));
        check_object(gpa, bytes) catch |err| {
            std.log.err("{s}: {}", .{ path, err });
            return err;
        };
    }
}

fn check_object(gpa: std.mem.Allocator, bytes: []const u8) !void {
    var reader = std.Io.Reader.fixed(bytes);
    const header = try elf.Header.read(&reader);
    if (header.is_64 or header.endian != .little or header.machine != .ARM or header.type != .REL or
        header.shentsize != @sizeOf(elf.Elf32.Shdr)) return error.UnexpectedObjectFormat;

    var section_reader = std.Io.Reader.fixed(try region(bytes, @intCast(header.shoff), @as(usize, header.shnum) * header.shentsize));
    const sections = try gpa.alloc(elf.Elf32.Shdr, header.shnum);
    for (sections) |*section| section.* = try section_reader.takeStruct(elf.Elf32.Shdr, .little);

    var symtab: ?elf.Elf32.Shdr = null;
    for (sections) |section| switch (section.type) {
        .SYMTAB => symtab = section,
        .REL, .RELA => if (section.size != 0) return error.RelocationInObject,
        else => {},
    };

    const symbols = symtab orelse return error.MissingSymbolTable;
    if (symbols.link >= sections.len or symbols.entsize != @sizeOf(elf.Elf32.Sym) or
        sections[symbols.link].type != .STRTAB) return error.InvalidSymbolTable;
    const strings = sections[symbols.link];
    const names = try region(bytes, strings.offset, strings.size);
    var symbol_reader = std.Io.Reader.fixed(try region(bytes, symbols.offset, symbols.size));

    var functions: [exports.len]?Function = @splat(null);
    var mappings: std.ArrayList(Mapping) = .empty;
    // ELF reserves symbol table entry zero as the null symbol.
    const symbol_count = symbols.size / symbols.entsize;
    if (symbol_count == 0 or symbols.size % symbols.entsize != 0) return error.InvalidSymbolTable;
    try symbol_reader.discardAll(symbols.entsize);
    for (1..symbol_count) |_| {
        const symbol = try symbol_reader.takeStruct(elf.Elf32.Sym, .little);
        const name_end = std.mem.findScalarPos(u8, names, symbol.name, 0) orelse return error.InvalidSymbolName;
        const name = names[symbol.name..name_end];
        if (symbol.shndx == 0) {
            std.log.err("undefined symbol {s}", .{name});
            return error.UndefinedSymbol;
        }
        const executable = symbol.shndx < sections.len and sections[symbol.shndx].flags.shf.EXECINSTR;
        for (exports, 0..) |expected, i| {
            if (std.mem.eql(u8, name, expected)) {
                if (functions[i] != null or !executable or symbol.info.type != .FUNC or symbol.info.bind != .GLOBAL)
                    return error.InvalidMemoryExport;
                if (symbol.value & 1 == 0 or symbol.size == 0) return error.InvalidThumbFunction;
                const start = symbol.value & ~@as(u32, 1);
                functions[i] = .{
                    .name = name,
                    .section = symbol.shndx,
                    .start = start,
                    .end = std.math.add(u32, start, symbol.size) catch return error.InvalidThumbFunction,
                };
            }
        }

        if (executable and name.len >= 2 and name[0] == '$' and (name.len == 2 or name[2] == '.')) {
            switch (name[1]) {
                'd', 't' => try mappings.append(gpa, .{ .section = symbol.shndx, .offset = symbol.value, .data = name[1] == 'd' }),
                else => return error.UnexpectedMappingSymbol,
            }
        }
    }
    var routines: [exports.len]Function = undefined;
    for (exports, functions, &routines) |name, function, *routine| {
        routine.* = function orelse {
            std.log.err("missing export {s}", .{name});
            return error.MissingMemoryExport;
        };
    }

    for (routines) |function| {
        const section = sections[function.section];
        const code = try region(bytes, section.offset, section.size);
        check_function(code, function, &routines, mappings.items) catch |err| {
            std.log.err("{s}: {}", .{ function.name, err });
            return err;
        };
    }
}

fn region(bytes: []const u8, offset: usize, size: usize) ![]const u8 {
    if (offset > bytes.len or size > bytes.len - offset) return error.TruncatedObject;
    return bytes[offset..][0..size];
}

fn check_function(section: []const u8, function: Function, functions: []const Function, mappings: []const Mapping) !void {
    // LLVM can include a trailing literal pool in the function's ELF size.
    var end = function.end;
    for (mappings) |mapping| {
        if (mapping.section == function.section and mapping.data and mapping.offset >= function.start)
            end = @min(end, mapping.offset);
    }
    for (mappings) |mapping| {
        if (mapping.section == function.section and !mapping.data and mapping.offset >= end and mapping.offset < function.end)
            return error.InlineDataSplitsFunction;
    }
    if (end <= function.start or function.end > section.len) return error.InvalidThumbFunction;

    var reader = std.Io.Reader.fixed(section[function.start..end]);
    while (reader.seek < reader.end) {
        const address = function.start + reader.seek;
        const first = try reader.takeInt(u16, .little);
        // Arm DDI 0403E.e, A5.1.1: these three prefixes start 32-bit Thumb instructions.
        const second = if (first >= 0xe800) try reader.takeInt(u16, .little) else null;
        const displacement = branch_displacement(first, second) catch |err| {
            std.log.err("unexpected call at section offset 0x{x}", .{address});
            return err;
        } orelse continue;
        const target = @as(i64, @intCast(address)) + 4 + displacement;
        if (target < function.start or target >= end) {
            std.log.err("branch at 0x{x} leaves the routine for section offset {x}", .{ address, target });
            return error.UnexpectedBranch;
        }
        for (functions) |entry| {
            if (entry.section == function.section and target == entry.start) {
                std.log.err("branch at 0x{x} targets the entry of {s}", .{ address, entry.name });
                return error.UnexpectedBranch;
            }
        }
    }
}

// Arm DDI 0403E.e, A5 and A7. Match only immediate BL/BLX and B encodings.
fn branch_displacement(first: u16, second: ?u16) error{UnexpectedCall}!?i32 {
    if (second) |low| {
        if (first & 0xf800 == 0xf000) {
            const sign: u32 = (first >> 10) & 1;
            const j1: u32 = (low >> 13) & 1;
            const j2: u32 = (low >> 11) & 1;
            switch (low & 0xd000) {
                0x8000 => { // B<c>.W T3 (conditions 14 and 15 encode other instructions)
                    if ((first >> 6) & 0xf < 14) {
                        const bits = (sign << 20) | (j2 << 19) | (j1 << 18) |
                            (@as(u32, first & 0x3f) << 12) | (@as(u32, low & 0x7ff) << 1);
                        return @as(i21, @bitCast(@as(u21, @truncate(bits))));
                    }
                },
                0x9000 => { // B.W T4
                    const imm_hi1 = 1 ^ (j1 ^ sign);
                    const imm_hi2 = 1 ^ (j2 ^ sign);
                    const bits = (sign << 24) | (imm_hi1 << 23) | (imm_hi2 << 22) |
                        (@as(u32, first & 0x3ff) << 12) | (@as(u32, low & 0x7ff) << 1);
                    return @as(i25, @bitCast(@as(u25, @truncate(bits))));
                },
                0xd000 => return error.UnexpectedCall, // BL T1
                0xc000 => if (low & 1 == 0) return error.UnexpectedCall, // BLX T2 has bit 0 clear
                else => {},
            }
        }
    } else {
        if (first & 0xf800 == 0xe000) // B T2
            return @as(i12, @bitCast(@as(u12, @truncate(first << 1))));
        if (first & 0xf000 == 0xd000 and (first >> 8) & 0xf < 14) // B<c> T1
            return @as(i9, @bitCast(@as(u9, @truncate(first << 1))));
    }
    return null;
}
