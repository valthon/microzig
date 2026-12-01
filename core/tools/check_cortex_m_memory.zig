//! Check the standalone ReleaseSmall memory exports for calls and relocations.

const std = @import("std");
const elf = std.elf;

const exports = [_][]const u8{ "memcpy", "memset", "memmove" };

const Function = struct {
    name: []const u8,
    section: u16,
    start: usize,
    end: usize,
    outlined: bool,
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
        .REL, .RELA => {
            if (section.info >= sections.len) return error.InvalidSectionIndex;
            // Unwind metadata has its own relocations. Code must have none.
            if (section.size != 0 and sections[section.info].flags.shf.EXECINSTR)
                return error.RelocationInCode;
        },
        else => {},
    };

    const symbols = symtab orelse return error.MissingSymbolTable;
    if (symbols.link >= sections.len or symbols.entsize != @sizeOf(elf.Elf32.Sym) or
        sections[symbols.link].type != .STRTAB) return error.InvalidSymbolTable;
    const strings = sections[symbols.link];
    const names = try region(bytes, strings.offset, strings.size);
    var symbol_reader = std.Io.Reader.fixed(try region(bytes, symbols.offset, symbols.size));

    var functions: std.ArrayList(Function) = .empty;
    var mappings: std.ArrayList(Mapping) = .empty;
    var found: [exports.len]bool = @splat(false);
    for (0..symbols.size / symbols.entsize) |_| {
        const symbol = try symbol_reader.takeStruct(elf.Elf32.Sym, .little);
        const name_end = std.mem.findScalarPos(u8, names, symbol.name, 0) orelse return error.InvalidSymbolName;
        const name = names[symbol.name..name_end];
        const executable = symbol.shndx != 0 and symbol.shndx < sections.len and
            sections[symbol.shndx].flags.shf.EXECINSTR;
        for (exports, 0..) |expected, i| {
            if (std.mem.eql(u8, name, expected)) {
                if (found[i] or !executable or symbol.info.type != .FUNC or symbol.info.bind != .GLOBAL)
                    return error.InvalidMemoryExport;
                found[i] = true;
            }
        }

        if (!executable) continue;
        if (symbol.info.type == .FUNC) {
            if (symbol.value & 1 == 0 or symbol.size == 0) return error.InvalidThumbFunction;
            const start = symbol.value & ~@as(u32, 1);
            const end = std.math.add(u32, start, symbol.size) catch return error.InvalidThumbFunction;
            try functions.append(gpa, .{
                .name = name,
                .section = symbol.shndx,
                .start = start,
                .end = end,
                .outlined = symbol.info.bind == .LOCAL and std.mem.startsWith(u8, name, "OUTLINED_FUNCTION_"),
            });
        } else if (name.len >= 2 and name[0] == '$' and (name.len == 2 or name[2] == '.')) {
            switch (name[1]) {
                'd', 't' => try mappings.append(gpa, .{ .section = symbol.shndx, .offset = symbol.value, .data = name[1] == 'd' }),
                else => return error.UnexpectedMappingSymbol,
            }
        }
    }
    for (exports, found) |name, present| {
        if (!present) {
            std.log.err("missing export {s}", .{name});
            return error.MissingMemoryExport;
        }
    }

    for (functions.items) |function| {
        const section = sections[function.section];
        const code = try region(bytes, section.offset, section.size);
        check_function(code, function, functions.items, mappings.items) catch |err| {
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
        const branch = decode_branch(first, second) catch |err| {
            std.log.err("indirect branch at section offset 0x{x}", .{address});
            return err;
        };
        if (branch) |jump| {
            const target = @as(i64, @intCast(address)) + 4 + jump.displacement;
            // A jump back to the function entry can be a recursive tail call.
            if (!jump.link and target > function.start and target < end) continue;
            if (jump.link and !function.outlined) {
                for (functions) |callee| {
                    if (callee.outlined and callee.section == function.section and target == callee.start)
                        break;
                } else {
                    std.log.err("unexpected call at 0x{x} to section offset {x}", .{ address, target });
                    return error.UnexpectedCall;
                }
                continue;
            }
            std.log.err("unexpected branch at 0x{x} to section offset {x}", .{ address, target });
            return error.UnexpectedBranch;
        }
    }
}

const Branch = struct {
    displacement: i32,
    link: bool = false,
};

// Arm DDI 0403E.e, A5 and A7. Recognize the control transfers relevant to
// these LLVM leaf routines and outlines, allowing the normal return forms.
fn decode_branch(first: u16, second: ?u16) !?Branch {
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
                        return .{ .displacement = @as(i21, @bitCast(@as(u21, @truncate(bits)))) };
                    }
                },
                0x9000, 0xd000 => { // B.W T4 and BL T1
                    const imm_hi1 = 1 ^ (j1 ^ sign);
                    const imm_hi2 = 1 ^ (j2 ^ sign);
                    const bits = (sign << 24) | (imm_hi1 << 23) | (imm_hi2 << 22) |
                        (@as(u32, first & 0x3ff) << 12) | (@as(u32, low & 0x7ff) << 1);
                    return .{
                        .displacement = @as(i25, @bitCast(@as(u25, @truncate(bits)))),
                        .link = low & 0x4000 != 0,
                    };
                },
                0xc000 => return error.IndirectBranch, // BLX immediate
                else => {},
            }
        }
        if ((first & 0xfff0 == 0xe8d0 and low & 0xffe0 == 0xf000) or // TBB/TBH
            ((first & 0xfff0 == 0xf850 or first & 0xfff0 == 0xf8d0) and low >> 12 == 15) or // LDR PC
            ((first & 0xffd0 == 0xe890 or first & 0xffd0 == 0xe910) and low & 0x8000 != 0 and first != 0xe8bd)) // LDM PC except POP.W
            return error.IndirectBranch;
    } else {
        if (first & 0xf800 == 0xe000) // B T2
            return .{ .displacement = @as(i12, @bitCast(@as(u12, @truncate(first << 1)))) };
        if (first & 0xf000 == 0xd000 and (first >> 8) & 0xf < 14) // B<c> T1
            return .{ .displacement = @as(i9, @bitCast(@as(u9, @truncate(first << 1)))) };
        if (first & 0xf500 == 0xb100) // CBZ/CBNZ
            return .{ .displacement = ((first >> 3) & 0x40) | ((first >> 2) & 0x3e) };
        if ((first & 0xff00 == 0x4700 and first != 0x4770) or // BX/BLX except BX LR
            ((first & 0xff00 == 0x4400 or first & 0xff00 == 0x4600) and first & 0x87 == 0x87)) // ADD/MOV PC
            return error.IndirectBranch;
    }
    return null;
}
