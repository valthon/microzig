//! Checks that a Cortex-M image starts in MicroZig's start-up code, then copies it to the output, so
//! that every file made from the image depends on the check.
//!
//! The processor takes its first program counter from the second word of the vector table, not from
//! the entry point in the ELF header, so a wrong word there links, flashes and never runs.

const std = @import("std");
const elf = std.elf;

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(allocator);
    if (args.len != 3) return error.UsageError;

    const cwd: std.Io.Dir = .cwd();
    const image = try cwd.readFileAlloc(init.io, args[1], allocator, .unlimited);
    check(image) catch |err| {
        std.log.err("{s}: {t}", .{ args[1], err });
        std.process.exit(1);
    };
    try cwd.writeFile(init.io, .{ .sub_path = args[2], .data = image });
}

fn check(image: []const u8) !void {
    var header_reader: std.Io.Reader = .fixed(image);
    const header = try elf.Header.read(&header_reader);
    if (header.is_64 or header.endian != .little or header.machine != .ARM or
        header.shentsize != @sizeOf(elf.Elf32.Shdr) or header.phentsize != @sizeOf(elf.Elf32.Phdr))
        return error.UnexpectedFormat;

    const table = try find_symbol(image, header, "_vector_table");
    // Symbols and vectors both carry the Thumb bit in bit 0.
    const start = try find_symbol(image, header, "_start") | 1;
    const reset = try read_word(image, header, table + 4);
    if (reset != start) {
        std.log.err("the reset vector is 0x{x:0>8}, but the start-up code is at 0x{x:0>8}", .{ reset, start });
        return error.WrongResetVector;
    }
}

fn find_symbol(image: []const u8, header: elf.Header, name: []const u8) !u32 {
    for (0..header.shnum) |i| {
        const section = try read(elf.Elf32.Shdr, image, header.shoff + i * header.shentsize);
        if (section.type != .SYMTAB) continue;
        const strings = try read(elf.Elf32.Shdr, image, header.shoff + @as(u64, section.link) * header.shentsize);

        for (0..section.size / @sizeOf(elf.Elf32.Sym)) |j| {
            const symbol = try read(elf.Elf32.Sym, image, section.offset + j * @sizeOf(elf.Elf32.Sym));
            if (symbol.info.bind != .GLOBAL) continue;
            const name_offset = @as(u64, strings.offset) + symbol.name;
            if (name_offset >= image.len) return error.Truncated;
            if (std.mem.eql(u8, std.mem.sliceTo(image[@intCast(name_offset)..], 0), name)) return symbol.value;
        }
    }
    std.log.err("no global symbol {s}", .{name});
    return error.MissingSymbol;
}

fn read_word(image: []const u8, header: elf.Header, address: u32) !u32 {
    for (0..header.phnum) |i| {
        const segment = try read(elf.Elf32.Phdr, image, header.phoff + i * header.phentsize);
        if (segment.type != .LOAD or address < segment.vaddr) continue;
        const offset = address - segment.vaddr;
        if (@as(u64, offset) + 4 > segment.filesz) continue;
        return read(u32, image, @as(u64, segment.offset) + offset);
    }
    return error.VectorTableNotLoaded;
}

fn read(comptime T: type, image: []const u8, offset: u64) !T {
    if (offset > image.len or @sizeOf(T) > image.len - offset) return error.Truncated;
    var reader: std.Io.Reader = .fixed(image[@intCast(offset)..]);
    return if (T == u32) reader.takeInt(u32, .little) else reader.takeStruct(T, .little);
}
