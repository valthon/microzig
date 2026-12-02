//! Check a linked ESP32-C6 or ESP32-H2 BLE image: the callbacks the controller calls from
//! its IRAM code, and the tables it reads them from, are in RAM, and none of that code reaches
//! flash except through the exits the port documents (see `hal/radio/ble/npl.zig`).
//!
//! The image is linked with `--emit-relocs`, so every address the linker resolved stays
//! recorded against the instruction or data word that uses it. From the roots the check
//! follows those relocations through every port function and data object in RAM that they
//! reach, and fails on any that resolves into flash other than a call into a documented
//! exit. A flash address therefore fails the check where the code first forms it, however it
//! is later moved, spilled or passed on. A `lui` with no relocation whose value, plus any
//! 12-bit offset, could reach flash (a numeric address) fails as well, as does a relocation
//! type the check does not know. Calls
//! the assembler resolved inside one section leave no relocation, so the walk also decodes
//! direct jumps and `auipc` pairs to follow them.
//! Calls through function pointers loaded at run time, and the blob's own code, are outside
//! the walk.
const std = @import("std");
const elf = std.elf;

/// NPL callbacks IDF v6.1.1 leaves in flash (bt/porting/npl/freertos/src/npl_os_freertos.c).
const npl_flash_callbacks = [_][]const u8{
    "eventq_init", "eventq_deinit", "mutex_init",   "mutex_deinit",
    "sem_init",    "sem_deinit",    "callout_init", "callout_deinit",
};
/// `abi.ExtFuncs` words of the hooks IDF marks IRAM_ATTR (bt/controller/{esp32c6,esp32h2}/bt.c):
/// assert, random and reset_modem.
const ext_ram_words = [_]usize{ 7, 8, 11 };
const ext_words = 13;
const ext_magic = 0xa5a5a5a5;
/// Global entry points the controller imports (bt/porting/mem/os_mempool.c MEMPOOL_IRAM_ATTR).
const mempool_roots = [_][]const u8{ "os_memblock_get", "os_memblock_put" };

const Section = struct { name: []const u8, addr: u32, size: u32, offset: u32, flash: bool, bits: bool, code: bool };
const Symbol = struct { name: []const u8, addr: u32, size: u32 };
const Relocation = struct { site: u32, target: u32, kind: u32 };

/// RISC-V relocation types (psABI): the ones that point at what an instruction or data word
/// uses, and the ones that only annotate another relocation or the linker's own work.
const reference_kinds = [_]u32{
    1, // R_RISCV_32
    16, // R_RISCV_BRANCH
    17, // R_RISCV_JAL
    18, // R_RISCV_CALL
    19, // R_RISCV_CALL_PLT
    23, // R_RISCV_PCREL_HI20
    26, // R_RISCV_HI20
    27, // R_RISCV_LO12_I
    28, // R_RISCV_LO12_S
    44, // R_RISCV_RVC_BRANCH
    45, // R_RISCV_RVC_JUMP
};
const annotation_kinds = [_]u32{
    24, // R_RISCV_PCREL_LO12_I: points at its PCREL_HI20, which carries the target
    25, // R_RISCV_PCREL_LO12_S
    43, // R_RISCV_ALIGN
    51, // R_RISCV_RELAX
};

const Image = struct {
    bytes: []const u8,
    sections: []const Section,
    /// Function and data symbols with a size, sorted by address; aliases share an address.
    symbols: []const Symbol,
    objects: []const Symbol,
    /// Relocations against allocated sections, sorted by site.
    relocations: []const Relocation,

    fn section_at(image: Image, addr: u32) ?Section {
        for (image.sections) |section|
            if (addr >= section.addr and addr - section.addr < section.size) return section;
        return null;
    }

    /// Any flash in [low, high].
    fn flash_within(image: Image, low: u32, high: u32) bool {
        for (image.sections) |section| {
            if (!section.flash) continue;
            if (low <= section.addr + section.size - 1 and section.addr <= high) return true;
        }
        return false;
    }

    fn in_flash(image: Image, addr: u32) bool {
        const section = image.section_at(addr) orelse return false;
        return section.flash;
    }

    /// Every symbol that contains `addr`.
    fn symbols_at(image: Image, arena: std.mem.Allocator, addr: u32) ![]const Symbol {
        var out: std.ArrayList(Symbol) = .empty;
        const last = std.sort.upperBound(Symbol, image.symbols, addr, struct {
            fn order(key: u32, symbol: Symbol) std.math.Order {
                return std.math.order(key, symbol.addr);
            }
        }.order);
        var i = last;
        // Symbols are sorted by start; a containing symbol starts at or before `addr`. Sizes
        // are bounded by the section, so scan back until a section's worth of distance.
        while (i > 0) {
            i -= 1;
            const symbol = image.symbols[i];
            if (addr - symbol.addr < symbol.size) try out.append(arena, symbol);
            if (addr - symbol.addr > 0x100000) break;
        }
        return out.items;
    }

    fn named(image: Image, name: []const u8) ?Symbol {
        for (image.symbols) |symbol| if (std.mem.eql(u8, symbol.name, name)) return symbol;
        return null;
    }

    fn read(image: Image, addr: u32, len: usize) ?[]const u8 {
        const section = image.section_at(addr) orelse return null;
        if (!section.bits or addr - section.addr + len > section.size) return null;
        return image.bytes[section.offset + (addr - section.addr) ..][0..len];
    }

    fn word(image: Image, addr: u32) ?u32 {
        const raw = image.read(addr, 4) orelse return null;
        return std.mem.readInt(u32, raw[0..4], .little);
    }

    fn relocations_in(image: Image, start: u32, len: u32) []const Relocation {
        const order = struct {
            fn order(key: u32, relocation: Relocation) std.math.Order {
                return std.math.order(key, relocation.site);
            }
        }.order;
        const first = std.sort.lowerBound(Relocation, image.relocations, start, order);
        const last = std.sort.lowerBound(Relocation, image.relocations, start +% len, order);
        return image.relocations[first..@max(first, last)];
    }

    /// The end of the code or data that starts at `addr` and has no symbol of its own (a
    /// jump table or anonymous constant): the next symbol or the section's end.
    fn extent(image: Image, addr: u32) u32 {
        const section = image.section_at(addr) orelse return 0;
        var end = section.addr + section.size;
        for (image.symbols) |symbol| if (symbol.addr > addr and symbol.addr < end) {
            end = symbol.addr;
        };
        return end - addr;
    }
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 2) return error.ExpectedElfPath;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .limited(64 * 1024 * 1024));
    const failures = try check(arena, bytes);
    if (failures != 0) {
        std.log.err("{s}: {d} BLE RAM placement failures", .{ args[1], failures });
        return error.BleCallbackInFlash;
    }
}

/// The number of placement failures in a linked image.
pub fn check(arena: std.mem.Allocator, bytes: []const u8) !usize {
    const image = try load(arena, bytes);
    var failures: usize = 0;
    const roots = try find_roots(arena, image, &failures);
    failures += try walk(arena, image, roots);
    return failures;
}

fn load(arena: std.mem.Allocator, bytes: []const u8) !Image {
    var reader = std.Io.Reader.fixed(bytes);
    const header = try elf.Header.read(&reader);
    if (header.is_64 or header.machine != .RISCV or header.endian != .little) return error.ExpectedRiscv32Elf;

    var headers: std.ArrayList(elf.Elf64_Shdr) = .empty;
    var it = header.iterateSectionHeadersBuffer(bytes);
    while (try it.next()) |shdr| try headers.append(arena, shdr);
    const shstr = headers.items[header.shstrndx];
    const section_names = bytes[@intCast(shstr.sh_offset)..][0..@intCast(shstr.sh_size)];

    var sections: std.ArrayList(Section) = .empty;
    var symbols: std.ArrayList(Symbol) = .empty;
    var objects: std.ArrayList(Symbol) = .empty;
    var table: []const elf.Elf32.Sym = &.{};
    for (headers.items) |shdr| {
        if (shdr.sh_flags & elf.SHF_ALLOC != 0 and shdr.sh_size != 0) {
            const name = std.mem.sliceTo(section_names[shdr.sh_name..], 0);
            try sections.append(arena, .{
                .name = name,
                .addr = @intCast(shdr.sh_addr),
                .size = @intCast(shdr.sh_size),
                .offset = @intCast(shdr.sh_offset),
                .flash = std.mem.startsWith(u8, name, ".flash"),
                .bits = shdr.sh_type != elf.SHT_NOBITS,
                .code = shdr.sh_flags & elf.SHF_EXECINSTR != 0,
            });
        }
        if (shdr.sh_type != elf.SHT_SYMTAB) continue;
        const strings = headers.items[shdr.sh_link];
        const names = bytes[@intCast(strings.sh_offset)..][0..@intCast(strings.sh_size)];
        table = try read_array(arena, elf.Elf32.Sym, bytes, shdr);
        for (table) |symbol| {
            if (symbol.shndx == elf.SHN_UNDEF or symbol.size == 0) continue;
            const entry: Symbol = .{ .name = std.mem.sliceTo(names[symbol.name..], 0), .addr = symbol.value, .size = symbol.size };
            switch (symbol.info.type) {
                .FUNC => try symbols.append(arena, entry),
                .OBJECT => {
                    try symbols.append(arena, entry);
                    try objects.append(arena, entry);
                },
                else => {},
            }
        }
    }
    if (symbols.items.len == 0) return error.MissingSymbols;

    var relocations: std.ArrayList(Relocation) = .empty;
    for (headers.items) |shdr| {
        if (shdr.sh_type != elf.SHT_RELA) continue;
        if (headers.items[shdr.sh_info].sh_flags & elf.SHF_ALLOC == 0) continue;
        for (try read_array(arena, elf.Elf32.Rela, bytes, shdr)) |rela| {
            const info: u32 = @bitCast(rela.info);
            const index = info >> 8;
            if (index >= table.len) return error.BadRelocation;
            try relocations.append(arena, .{
                .site = rela.offset,
                .target = table[index].value +% @as(u32, @bitCast(rela.addend)),
                .kind = info & 0xff,
            });
        }
    }
    if (relocations.items.len == 0) return error.MissingRelocations; // linked without --emit-relocs

    std.mem.sort(Symbol, symbols.items, {}, struct {
        fn less(_: void, a: Symbol, b: Symbol) bool {
            return a.addr < b.addr;
        }
    }.less);
    std.mem.sort(Relocation, relocations.items, {}, struct {
        fn less(_: void, a: Relocation, b: Relocation) bool {
            return a.site < b.site;
        }
    }.less);
    return .{
        .bytes = bytes,
        .sections = sections.items,
        .symbols = symbols.items,
        .objects = objects.items,
        .relocations = relocations.items,
    };
}

fn read_array(arena: std.mem.Allocator, comptime T: type, bytes: []const u8, shdr: elf.Elf64_Shdr) ![]const T {
    const count: usize = @intCast(shdr.sh_size / @sizeOf(T));
    const out = try arena.alloc(T, count);
    var reader = std.Io.Reader.fixed(bytes[@intCast(shdr.sh_offset)..][0..@intCast(shdr.sh_size)]);
    for (out) |*item| item.* = try reader.takeStruct(T, .little);
    return out;
}

fn find_object(image: Image, comptime prefix: []const u8, comptime suffix: []const u8) !Symbol {
    var found: ?Symbol = null;
    for (image.objects) |object| {
        if (!std.mem.startsWith(u8, object.name, prefix) or !std.mem.endsWith(u8, object.name, suffix)) continue;
        if (found != null) return error.DuplicateTable;
        found = object;
    }
    return found orelse {
        std.log.err("missing table {s}*{s}", .{ prefix, suffix });
        return error.MissingTable;
    };
}

/// A function that starts at `addr` whose name, or one of its aliases', satisfies `predicate`.
fn starting_at(image: Image, addr: u32, predicate: anytype) ?Symbol {
    var i = std.sort.lowerBound(Symbol, image.symbols, addr, struct {
        fn order(key: u32, symbol: Symbol) std.math.Order {
            return std.math.order(key, symbol.addr);
        }
    }.order);
    while (i < image.symbols.len and image.symbols[i].addr == addr) : (i += 1) {
        if (predicate.matches(image.symbols[i].name)) return image.symbols[i];
    }
    return null;
}

const Any = struct {
    fn matches(_: Any, _: []const u8) bool {
        return true;
    }
};
const Prefix = struct {
    prefix: []const u8,
    fn matches(p: Prefix, name: []const u8) bool {
        return std.mem.startsWith(u8, name, p.prefix);
    }
};
const Exit = struct {
    fn matches(_: Exit, name: []const u8) bool {
        return allowed_exit(name);
    }
};

fn find_roots(arena: std.mem.Allocator, image: Image, failures: *usize) ![]const Symbol {
    var roots: std.ArrayList(Symbol) = .empty;
    const npl = try find_object(image, "hal.radio.ble.npl.funcs", "");
    const ext = try find_object(image, "hal.radio.ble.controller.", ".ext_funcs");
    for ([_]Symbol{ npl, ext }) |table| if (image.in_flash(table.addr)) {
        std.log.err("table {s} is in flash at 0x{x}", .{ table.name, table.addr });
        failures.* += 1;
    };

    const npl_prefix = "hal.radio.ble.npl.";
    var offset: u32 = 0;
    while (offset < npl.size) : (offset += 4) {
        const target = image.word(npl.addr + offset) orelse return error.UnreadableTable;
        if (target == 0) continue;
        const callback = starting_at(image, target, Prefix{ .prefix = npl_prefix }) orelse {
            std.log.err("NPL table entry 0x{x} is not a port callback", .{target});
            return error.UnknownCallback;
        };
        if (one_of(callback.name[npl_prefix.len..], &npl_flash_callbacks)) continue;
        try add_root(arena, image, &roots, callback, failures);
    }

    if (ext.size != ext_words * 4 or image.word(ext.addr + (ext_words - 1) * 4) != ext_magic)
        return error.UnexpectedExtFuncsLayout;
    for (ext_ram_words) |index| {
        const target = image.word(ext.addr + @as(u32, @intCast(index)) * 4) orelse return error.UnreadableTable;
        try add_root(arena, image, &roots, starting_at(image, target, Any{}) orelse return error.UnknownCallback, failures);
    }

    for (mempool_roots) |name| {
        const function = image.named(name) orelse {
            std.log.err("missing {s}", .{name});
            return error.MissingCallback;
        };
        try add_root(arena, image, &roots, function, failures);
    }
    return roots.items;
}

fn add_root(arena: std.mem.Allocator, image: Image, roots: *std.ArrayList(Symbol), function: Symbol, failures: *usize) !void {
    if (image.in_flash(function.addr)) {
        std.log.err("callback {s} is in flash at 0x{x}", .{ function.name, function.addr });
        failures.* += 1;
        return;
    }
    try roots.append(arena, function);
}

fn one_of(name: []const u8, comptime list: []const []const u8) bool {
    for (list) |entry| if (std.mem.eql(u8, name, entry)) return true;
    return false;
}

/// The documented ways out of RAM: calls into the scheduler, into the application's allocator
/// through `npl.alloc`, and into the port's cold functions that only panic, which are named
/// `fail` or `fail_*`.
fn allowed_exit(name: []const u8) bool {
    if (std.mem.startsWith(u8, name, "hal.rtos.")) return true;
    if (std.mem.startsWith(u8, name, "hal.radio.ble.npl.alloc")) return true;
    if (!std.mem.startsWith(u8, name, "hal.")) return false;
    const last = name[if (std.mem.findScalarLast(u8, name, '.')) |dot| dot + 1 else 0..];
    return std.mem.eql(u8, last, "fail") or std.mem.startsWith(u8, last, "fail_");
}

/// Port code and data are Zig, whose symbol names are qualified; the blob's C symbols are
/// not. The scheduler is the boundary: its code is not walked, wherever it is placed.
fn port_symbol(name: []const u8) bool {
    return std.mem.findScalar(u8, name, '.') != null and !std.mem.startsWith(u8, name, "hal.rtos.");
}

fn is_call(kind: u32) bool {
    return kind == 18 or kind == 19; // R_RISCV_CALL, R_RISCV_CALL_PLT
}

fn one_of_kind(kind: u32, comptime list: []const u32) bool {
    return std.mem.findScalar(u32, list, kind) != null;
}

/// Follow relocations from the roots through port code and data in RAM. Returns the number
/// of references into flash that are not a call into a documented exit.
fn walk(arena: std.mem.Allocator, image: Image, roots: []const Symbol) !usize {
    var failures: usize = 0;
    var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
    var queue: std.ArrayList(Symbol) = .empty;
    try queue.appendSlice(arena, roots);
    while (queue.pop()) |item| {
        if ((try seen.getOrPut(arena, item.addr)).found_existing) continue;
        for (image.relocations_in(item.addr, item.size)) |relocation| {
            if (one_of_kind(relocation.kind, &annotation_kinds)) continue;
            if (!one_of_kind(relocation.kind, &reference_kinds)) {
                std.log.err("{s}: relocation type {d} at 0x{x} is not one the check knows", .{ item.name, relocation.kind, relocation.site });
                failures += 1;
                continue;
            }
            const target = relocation.target;
            if (target >= item.addr and target - item.addr < item.size) continue;
            if (image.in_flash(target)) {
                if (is_call(relocation.kind) and starting_at(image, target, Exit{}) != null) continue;
                const what = try image.symbols_at(arena, target);
                std.log.err("{s} at 0x{x} references flash 0x{x} ({s})", .{
                    item.name,
                    relocation.site,
                    target,
                    if (what.len != 0) what[0].name else "data",
                });
                failures += 1;
                continue;
            }
            const containing = try image.symbols_at(arena, target);
            if (containing.len == 0) {
                // A jump table or anonymous constant: walk it up to the next symbol.
                if (image.section_at(target) != null)
                    try queue.append(arena, .{ .name = item.name, .addr = target, .size = image.extent(target) });
                continue;
            }
            for (containing) |symbol| if (port_symbol(symbol.name)) {
                try queue.append(arena, symbol);
                break;
            };
        }
        failures += numeric_flash_addresses(image, item);
        for (try same_section_targets(arena, image, item)) |target| {
            // A target in flash carries a relocation, which the loop above judged.
            if (image.in_flash(target)) continue;
            for (try image.symbols_at(arena, target)) |symbol| if (port_symbol(symbol.name)) {
                try queue.append(arena, symbol);
                break;
            };
        }
    }
    return failures;
}

fn sext(value: u32, comptime bits: u5) u32 {
    const shift: u5 = 32 - @as(u6, bits);
    return @bitCast(@as(i32, @bitCast(value << shift)) >> shift);
}

/// Calls and address loads the assembler resolved inside one section, which leave no
/// relocation: `jal`, `c.j`, `c.jal`, and `auipc` followed by `jalr`, `addi` or a load on the
/// same register. Functions placed together in `.ram_text` call each other this way.
fn same_section_targets(arena: std.mem.Allocator, image: Image, item: Symbol) ![]const u32 {
    const section = image.section_at(item.addr) orelse return &.{};
    if (!section.code) return &.{};
    const code = image.read(item.addr, item.size) orelse return &.{};
    var targets: std.ArrayList(u32) = .empty;
    var at: u32 = 0;
    while (at + 2 <= code.len) {
        const pc = item.addr + at;
        const half: u32 = std.mem.readInt(u16, code[at..][0..2], .little);
        if (half & 3 != 3) {
            const funct3 = half >> 13;
            if (half & 3 == 1 and (funct3 == 1 or funct3 == 5)) {
                const imm = ((half >> 12) & 1) << 11 | ((half >> 11) & 1) << 4 | ((half >> 9) & 3) << 8 |
                    ((half >> 8) & 1) << 10 | ((half >> 7) & 1) << 6 | ((half >> 6) & 1) << 7 |
                    ((half >> 3) & 7) << 1 | ((half >> 2) & 1) << 5;
                try targets.append(arena, pc +% sext(imm, 12));
            }
            at += 2;
            continue;
        }
        if (at + 4 > code.len) break;
        const insn = std.mem.readInt(u32, code[at..][0..4], .little);
        if (insn & 0x7f == 0x6f) {
            const imm = (insn >> 31) << 20 | ((insn >> 21) & 0x3ff) << 1 | ((insn >> 20) & 1) << 11 | ((insn >> 12) & 0xff) << 12;
            try targets.append(arena, pc +% sext(imm, 21));
        } else if (insn & 0x7f == 0x17 and at + 8 <= code.len) {
            const next = std.mem.readInt(u32, code[at + 4 ..][0..4], .little);
            const rd = (insn >> 7) & 31;
            const opcode = next & 0x7f;
            const paired = (opcode == 0x67 or opcode == 0x03 or (opcode == 0x13 and (next >> 12) & 7 == 0)) and
                (next >> 15) & 31 == rd;
            if (paired) try targets.append(arena, pc +% (insn & 0xfffff000) +% sext(next >> 20, 12));
        }
        at += 4;
    }
    return targets.items;
}

/// A `lui` that loads the upper bits of a flash address without a relocation: an address
/// written as a number, which the relocation walk cannot see.
fn numeric_flash_addresses(image: Image, item: Symbol) usize {
    const section = image.section_at(item.addr) orelse return 0;
    if (!section.code or section.flash) return 0;
    const code = image.read(item.addr, item.size) orelse return 0;
    var failures: usize = 0;
    var at: u32 = 0;
    while (at + 2 <= code.len) {
        if (code[at] & 3 != 3) {
            at += 2;
            continue;
        }
        if (at + 4 > code.len) break;
        const insn = std.mem.readInt(u32, code[at..][0..4], .little);
        // The signed 12-bit offset of the `addi`, load, store or `jalr` that completes the
        // address reaches 2 KiB either side of the `lui` value.
        const upper = insn & 0xfffff000;
        if (insn & 0x7f == 0x37 and image.flash_within(upper -% 0x800, upper +% 0x7ff) and
            image.relocations_in(item.addr + at, 1).len == 0)
        {
            std.log.err("{s} at 0x{x} forms an address within 2 KiB of flash from 0x{x} as a number", .{ item.name, item.addr + at, upper });
            failures += 1;
        }
        at += 4;
    }
    return failures;
}
