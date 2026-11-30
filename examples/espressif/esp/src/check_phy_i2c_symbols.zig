//! Check the linked C3 Wi-Fi example for the two strong PHY archive overrides.
const std = @import("std");
const elf = std.elf;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 2) return error.ExpectedElfPath;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .limited(16 * 1024 * 1024));
    var reader = std.Io.Reader.fixed(bytes);
    const header = try elf.Header.read(&reader);
    if (header.is_64 or header.machine != .RISCV) return error.ExpectedRiscv32Elf;

    var sections = header.iterateSectionHeadersBuffer(bytes);
    while (try sections.next()) |section| {
        if (section.sh_type != elf.SHT_SYMTAB) continue;
        var strings_section = header.iterateSectionHeadersBuffer(bytes);
        strings_section.index = section.sh_link;
        const strings = (try strings_section.next()) orelse return error.MissingStringTable;
        const names = bytes[@intCast(strings.sh_offset)..][0..@intCast(strings.sh_size)];
        var symbols = std.Io.Reader.fixed(bytes[@intCast(section.sh_offset)..][0..@intCast(section.sh_size)]);
        var found: [2]bool = @splat(false);
        while (symbols.seek < symbols.end) {
            const symbol = try symbols.takeStruct(elf.Elf32.Sym, header.endian);
            const name = std.mem.sliceTo(names[symbol.name..], 0);
            for ([_][]const u8{ "phy_i2c_enter_critical", "phy_i2c_exit_critical" }, &found) |expected, *seen| {
                if (!std.mem.eql(u8, name, expected)) continue;
                if (symbol.info.bind != .GLOBAL or symbol.info.type != .FUNC or symbol.shndx == elf.SHN_UNDEF) {
                    std.log.err("{s} is not a strong function definition", .{name});
                    return error.WeakPhyHook;
                }
                seen.* = true;
            }
        }
        if (found[0] and found[1]) return;
    }
    return error.MissingPhyHooks;
}
