//! The post-link check of the CH32V USBD path's placement ("Merged-stage code placement" in
//! docs/design/usb-device.md).
//!
//! Usage: `check_usbd_placement <elf> [<checked elf>]`. Reads the linked image's symbol table,
//! its code and the roots in `.ch32v_r0wait_roots`, walks the call graph from the roots and
//! fails, naming the chain that reached it, on each function on the path that lies outside
//! `[ch32v_usbd_placed_start, ch32v_usbd_placed_end)` and outside the `.data` output section.
//! When the check passes it writes a copy of the ELF to `<checked elf>`, so that everything
//! built from that copy depends on the check. An image without `ch32v_usbd_roots` and without
//! the gate service carries no requirement and is copied unchecked.
//!
//! The walk decodes the direct calls (`jal`, `c.jal`, `c.j`, a branch out of the function, and
//! `auipc` or `lui` with `jalr`) and the addresses a function forms (`lui` or `auipc` completed
//! by `addi`, a load or a store), and follows a formed address into a constant object's words,
//! transitively. It needs no relocations.
//!
//! Each indirect call or jump is resolved on its own, from the `Value` of the register that
//! feeds it on every path to it: a function's address, a word of a constant object holding
//! function addresses, or a word of a switch's table, whose words all lie inside the function.
//! A function on the path whose indirect calls are not resolved is on `listed_indirect_calls`,
//! by its full name, with the target set the walk takes from it: the irq_share dispatcher and
//! core's `DeviceInterface` methods that call through `vtable`. Any other unresolved indirect
//! call or jump fails, whatever the function's other sites resolve.

const std = @import("std");
const elf = std.elf;

/// Functions on the path that call through a table the scan cannot see, each matched by its
/// full symbol name and each declared `noinline`, with the target set the walk follows from
/// it. A listed name need not be present: Zig emits no symbol for a function the image never
/// calls. Adding an entry is a change to the design.
const listed_indirect_calls = [_]struct { name: []const u8, targets: TargetSet }{
    // `attach` is the only writer of its table but `detach`, and it exports every service it
    // is given into the roots section.
    .{ .name = "irq_share.dispatch", .targets = .roots_section },
    // The methods of core's `DeviceInterface` that call through its `vtable` field, which
    // `usbd.start` points at the USBD HAL's `vtable` constant.
    .{ .name = "core.usb.DeviceInterface.ep_writev", .targets = .usbd_vtable },
    .{ .name = "core.usb.DeviceInterface.ep_readv", .targets = .usbd_vtable },
    .{ .name = "core.usb.DeviceInterface.ep_listen", .targets = .usbd_vtable },
    .{ .name = "core.usb.DeviceInterface.ep_open", .targets = .usbd_vtable },
    .{ .name = "core.usb.DeviceInterface.ep_close_all", .targets = .usbd_vtable },
    .{ .name = "core.usb.DeviceInterface.set_halt", .targets = .usbd_vtable },
    .{ .name = "core.usb.DeviceInterface.set_address", .targets = .usbd_vtable },
    .{ .name = "core.usb.DeviceInterface.ep0_current", .targets = .usbd_vtable },
    .{ .name = "core.usb.DeviceInterface.ep_retire", .targets = .usbd_vtable },
    .{ .name = "core.usb.DeviceInterface.signal_resume", .targets = .usbd_vtable },
};
const TargetSet = enum {
    /// Every word of `.ch32v_r0wait_roots`.
    roots_section,
    /// The function entries of the USBD HAL's `vtable` constant, all of which `try_init`
    /// exports into `ch32v_usbd_roots`.
    usbd_vtable,
};

/// Code that runs only when no EP0 transfer can be in flight, or that ends in a panic; the
/// walk does not descend into it, and it may sit anywhere. Adding an entry is a change to the
/// design.
const Exit = union(enum) {
    /// A name that starts with this text.
    prefix: []const u8,
    /// A USBD function (`usbd.<type>.<name>`) whose last component is this.
    usbd_fn: []const u8,
};
const exits = [_]Exit{
    // The panic handler and what it calls: the image stops.
    .{ .prefix = "debug.FullPanic(" },
    .{ .prefix = "microzig.panic" },
    // Where the compiler inlines the handler into a caller, the loop it ends in.
    .{ .prefix = "microzig.hang" },
    .{ .prefix = "debug.no_panic" },
    .{ .prefix = "debug.simple_panic" },
    // The log functions and their formatting, which the log-level rule keeps off the
    // normal path.
    .{ .prefix = "log." },
    .{ .prefix = "Io.Writer." },
    .{ .prefix = "fmt." },
    .{ .prefix = "__zig_tag_name_" },
    // Run with the device detached or not yet attached.
    .{ .usbd_fn = "start" },
    .{ .usbd_fn = "stop" },
    .{ .usbd_fn = "usb_port_set" },
};

/// The vectors whose handlers enter the gate service: USB_HP_CAN1_TX and USB_LP_CAN1_RX0.
const gate_vectors = [_]u32{ 35, 36 };

const Section = struct { name: []const u8, addr: u32, size: u32, offset: u32, bits: bool, code: bool, writable: bool };
const Symbol = struct { name: []const u8, addr: u32, size: u32 };

const Image = struct {
    bytes: []const u8,
    sections: []const Section,
    /// Functions with a size, by address.
    functions: []const Symbol,
    /// Objects with a size, by address.
    objects: []const Symbol,
    /// Every defined symbol, in table order.
    all: []const Symbol,

    fn section_at(image: Image, addr: u32) ?Section {
        for (image.sections) |section| {
            if (addr >= section.addr and addr - section.addr < section.size) return section;
        }
        return null;
    }

    fn read(image: Image, addr: u32, len: u32) ?[]const u8 {
        const section = image.section_at(addr) orelse return null;
        if (!section.bits or addr - section.addr + len > section.size) return null;
        return image.bytes[section.offset + (addr - section.addr) ..][0..len];
    }

    fn word(image: Image, addr: u32) ?u32 {
        const bytes = image.read(addr, 4) orelse return null;
        return std.mem.readInt(u32, bytes[0..4], .little);
    }

    fn named(image: Image, name: []const u8) ?Symbol {
        for (image.all) |symbol| {
            if (std.mem.eql(u8, symbol.name, name)) return symbol;
        }
        return null;
    }

    fn containing(list: []const Symbol, addr: u32) ?Symbol {
        // The list is sorted by address; aliases share one.
        var found: ?Symbol = null;
        for (list) |symbol| {
            if (symbol.addr > addr) break;
            if (addr - symbol.addr < symbol.size) found = symbol;
        }
        return found;
    }

    fn function_containing(image: Image, addr: u32) ?Symbol {
        return containing(image.functions, addr);
    }

    fn function_at(image: Image, addr: u32) ?Symbol {
        const function = image.function_containing(addr) orelse return null;
        return if (function.addr == addr) function else null;
    }

    /// The read-only object holding `addr`. The vector table is not one: a small number in
    /// an object (a length, an offset) lands in it, and the check reads its two entries on the
    /// path itself.
    fn constant_object(image: Image, addr: u32) ?Symbol {
        const object = containing(image.objects, addr) orelse return null;
        if (std.mem.eql(u8, object.name, "vector_table") or std.mem.eql(u8, object.name, "main.vector_table")) return null;
        const section = image.section_at(object.addr) orelse return null;
        return if (section.bits and !section.writable) object else null;
    }

    fn in_data(image: Image, addr: u32) bool {
        for (image.sections) |section| {
            if (std.mem.eql(u8, section.name, ".data") and addr >= section.addr and addr - section.addr < section.size)
                return true;
        }
        return false;
    }
};

/// The failures of one check, as the lines it prints.
const Report = struct {
    arena: std.mem.Allocator,
    lines: std.ArrayList([]const u8) = .empty,
    /// With `explain`, every edge the walk takes, for reading a failure.
    explain: bool = false,
    notes: std.ArrayList([]const u8) = .empty,

    fn fail(report: *Report, comptime fmt: []const u8, args: anytype) !void {
        try report.lines.append(report.arena, try std.fmt.allocPrint(report.arena, fmt, args));
    }
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const explain = args.len == 3 and std.mem.eql(u8, args[2], "--explain");
    if (args.len < 2 or args.len > 3) {
        std.debug.print("usage: check_usbd_placement <elf> [<checked elf> | --explain]\n", .{});
        std.process.exit(2);
    }
    const bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .limited(64 * 1024 * 1024));
    var report: Report = .{ .arena = arena, .explain = explain };
    try check(arena, bytes, &report);
    for (report.notes.items) |line| std.debug.print("{s}\n", .{line});
    if (report.lines.items.len != 0) {
        for (report.lines.items) |line| std.debug.print("{s}\n", .{line});
        std.debug.print("{s}: {d} USBD placement failures\n", .{ args[1], report.lines.items.len });
        std.process.exit(1);
    }
    if (args.len == 3 and !explain) try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = args[2], .data = bytes });
}

/// Checks one linked image, adding each failure to `report`.
fn check(arena: std.mem.Allocator, bytes: []const u8, report: *Report) !void {
    const image = load(arena, bytes) catch |err| switch (err) {
        error.MissingSymbolTable => return report.fail("the image has no symbol table", .{}),
        else => return err,
    };
    const roots_array = image.named("ch32v_usbd_roots");
    const gate = for (image.functions) |function| {
        if (std.mem.eql(u8, base_name(function.name), "usbd.gate_service")) break function;
    } else null;
    if (roots_array == null) {
        if (gate != null)
            try report.fail("the image links usbd.gate_service without ch32v_usbd_roots", .{});
        return;
    }
    const start = image.named("ch32v_usbd_placed_start") orelse
        return report.fail("the image has no ch32v_usbd_placed_start", .{});
    const end = image.named("ch32v_usbd_placed_end") orelse
        return report.fail("the image has no ch32v_usbd_placed_end", .{});

    var walk: Walk = .{ .arena = arena, .image = image, .report = report, .low = start.addr, .high = end.addr };

    // The roots section: every word of each root symbol.
    for (image.all) |symbol| {
        if (!is_root_symbol(symbol.name)) continue;
        if (symbol.size % 4 != 0) {
            try report.fail("root symbol {s} has size {d}, not a whole number of words", .{ symbol.name, symbol.size });
            continue;
        }
        var at: u32 = 0;
        while (at < symbol.size) : (at += 4) {
            const target = image.word(symbol.addr + at) orelse {
                try report.fail("root symbol {s} at 0x{x} cannot be read", .{ symbol.name, symbol.addr + at });
                continue;
            };
            try walk.roots_section.append(arena, target);
            const function = image.function_at(target) orelse {
                try report.fail("root 0x{x} in {s} is not the start of a function", .{ target, symbol.name });
                continue;
            };
            try walk.push(function, null, symbol.name, symbol.addr + at);
        }
    }

    const vectors = image.named("vector_table") orelse return report.fail("the image has no vector_table", .{});
    for (gate_vectors) |vector| {
        // The first entry is the reset vector's, before `vector_table`.
        const entry = vectors.addr + 4 * (vector - 1);
        const target = image.word(entry) orelse
            return report.fail("vector {d} at 0x{x} cannot be read", .{ vector, entry });
        const function = image.function_at(target) orelse {
            try report.fail("vector {d}'s handler 0x{x} is not the start of a function", .{ vector, target });
            continue;
        };
        try walk.push(function, null, "vector", entry);
    }

    try walk.run();
}

fn is_root_symbol(name: []const u8) bool {
    return std.mem.eql(u8, name, "ch32v_usbd_roots") or
        std.mem.startsWith(u8, name, "ch32v_irq_share_root_") or
        std.mem.startsWith(u8, name, "ch32v_usbd_poll_root_");
}

/// A name to print: each argument list of a generic instance longer than a few words is
/// shortened to `(...)`, so that a USBD type's configuration does not fill the line.
fn display(arena: std.mem.Allocator, name: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var at: usize = 0;
    while (at < name.len) {
        if (name[at] != '(') {
            try out.append(arena, name[at]);
            at += 1;
            continue;
        }
        var depth: usize = 0;
        var end = at;
        while (end < name.len) : (end += 1) {
            if (name[end] == '(') depth += 1;
            if (name[end] == ')') {
                depth -= 1;
                if (depth == 0) break;
            }
        }
        if (end == name.len or end - at <= 40) {
            try out.appendSlice(arena, name[at..@min(end + 1, name.len)]);
        } else {
            try out.appendSlice(arena, "(...)");
        }
        at = end + 1;
    }
    return out.items;
}

/// The name without the `__func_<n>` suffix the compiler gives a generic instance.
fn base_name(name: []const u8) []const u8 {
    const at = std.mem.lastIndexOf(u8, name, "__func_") orelse return name;
    for (name[at + "__func_".len ..]) |c| {
        if (!std.ascii.isDigit(c)) return name;
    }
    return name[0..at];
}

fn is_exit(name: []const u8) bool {
    const base = base_name(name);
    for (exits) |exit| switch (exit) {
        .prefix => |prefix| if (std.mem.startsWith(u8, base, prefix)) return true,
        .usbd_fn => |last| if (std.mem.startsWith(u8, base, "usbd.") and base.len > last.len + 1 and
            std.mem.endsWith(u8, base, last) and base[base.len - last.len - 1] == '.') return true,
    };
    return false;
}

fn listed_indirect(name: []const u8) ?TargetSet {
    for (listed_indirect_calls) |entry| {
        if (std.mem.eql(u8, name, entry.name)) return entry.targets;
    }
    return null;
}

const Walk = struct {
    arena: std.mem.Allocator,
    image: Image,
    report: *Report,
    low: u32,
    high: u32,
    roots_section: std.ArrayList(u32) = .empty,
    queue: std.ArrayList(Symbol) = .empty,
    /// Each reached function's caller, for the chain a failure prints.
    parent: std.AutoHashMapUnmanaged(u32, ?u32) = .empty,

    fn push(walk: *Walk, function: Symbol, from: ?Symbol, how: []const u8, site: u32) !void {
        const entry = try walk.parent.getOrPut(walk.arena, function.addr);
        if (entry.found_existing) return;
        if (walk.report.explain) try walk.report.notes.append(walk.arena, try std.fmt.allocPrint(walk.arena, "{s} -> {s} ({s} 0x{x})", .{
            if (from) |caller| try display(walk.arena, caller.name) else "root", try display(walk.arena, function.name), try display(walk.arena, how), site,
        }));
        entry.value_ptr.* = if (from) |caller| caller.addr else null;
        try walk.queue.append(walk.arena, function);
    }

    fn chain(walk: *Walk, function: Symbol) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        var at: ?u32 = walk.parent.get(function.addr) orelse null;
        var depth: usize = 0;
        while (at) |addr| : (depth += 1) {
            if (depth == 64) break;
            const caller = walk.image.function_at(addr) orelse break;
            try out.print(walk.arena, "\n    called from {s}", .{try display(walk.arena, caller.name)});
            at = walk.parent.get(addr) orelse null;
        }
        return out.items;
    }

    fn placed(walk: *const Walk, function: Symbol) bool {
        return (function.addr >= walk.low and function.addr + function.size <= walk.high) or
            walk.image.in_data(function.addr);
    }

    fn run(walk: *Walk) !void {
        var next: usize = 0;
        while (next < walk.queue.items.len) : (next += 1) {
            const function = walk.queue.items[next];
            if (is_exit(function.name)) continue;
            if (!walk.placed(function)) {
                try walk.report.fail("{s} at 0x{x} is on the USBD path outside the placed group [0x{x}, 0x{x}){s}", .{
                    try display(walk.arena, function.name), function.addr, walk.low, walk.high, try walk.chain(function),
                });
            }
            try walk.scan(function);
        }
    }

    /// Follows the calls and formed addresses of one function.
    fn scan(walk: *Walk, function: Symbol) !void {
        const image = walk.image;
        const code = image.read(function.addr, function.size) orelse {
            try walk.report.fail("{s} at 0x{x} cannot be read", .{ try display(walk.arena, function.name), function.addr });
            return;
        };
        // The cases of a switch are entered from its table: the words of every table the
        // function forms are join points of the second decode.
        var entries: std.ArrayList(u32) = .empty;
        for ((try decode_function(walk.arena, image, function.addr, code, &.{})).addresses) |addr| {
            try walk.table_entries(addr, function, &entries);
        }
        const decoded = try decode_function(walk.arena, image, function.addr, code, entries.items);
        for (decoded.addresses) |addr| {
            if (image.function_containing(addr)) |target| {
                if (target.addr == function.addr) continue;
                if (target.addr == addr) try walk.push(target, function, "address", addr);
                continue;
            }
            try walk.follow_object(addr, function);
        }
        for (decoded.calls) |target_addr| {
            if (target_addr >= function.addr and target_addr - function.addr < function.size) continue;
            const target = image.function_containing(target_addr) orelse {
                try walk.report.fail("{s} at 0x{x} calls 0x{x}, which is in no function", .{ try display(walk.arena, function.name), function.addr, target_addr });
                continue;
            };
            try walk.push(target, function, "call", target_addr);
        }
        if (decoded.sites.len == 0) return;
        if (listed_indirect(function.name)) |set| switch (set) {
            // Every word of the roots section is already a root, `ch32v_usbd_roots` among
            // them.
            .roots_section, .usbd_vtable => return,
        };
        for (decoded.sites) |site| {
            if (try walk.resolve(site, function)) continue;
            try walk.report.fail("{s} at 0x{x} makes an indirect {s} that the check cannot resolve, at 0x{x}{s}", .{
                try display(walk.arena, function.name), function.addr, if (site.jump) "jump" else "call", site.pc, try walk.chain(function),
            });
        }
    }

    /// Whether the value that feeds one indirect call or jump names its targets, each of which
    /// the walk then follows: a function's address, or a word of a switch's table or of a
    /// constant object, taken at an index the decode does not know.
    fn resolve(walk: *Walk, site: Site, function: Symbol) !bool {
        const value = site.value orelse return false;
        switch (value) {
            .known => |addr| {
                const target = walk.image.function_at(addr) orelse return false;
                try walk.push(target, function, "address", site.pc);
                return true;
            },
            .element => |base| {
                if (walk.jump_table(base, function)) return true;
                const object = walk.image.constant_object(base) orelse return false;
                const bytes = walk.image.read(object.addr, object.size) orelse return false;
                var found = false;
                var at = (4 - object.addr % 4) % 4;
                while (at + 4 <= bytes.len) : (at += 4) {
                    const word = std.mem.readInt(u32, bytes[at..][0..4], .little);
                    if (word == 0) continue;
                    const target = walk.image.function_at(word) orelse continue;
                    found = true;
                    try walk.push(target, function, object.name, site.pc);
                }
                return found;
            },
            .upper, .indexed => return false,
        }
    }

    /// Appends the words of the switch table at `addr`, if it is one (`jump_table`).
    fn table_entries(walk: *const Walk, addr: u32, function: Symbol, out: *std.ArrayList(u32)) !void {
        if (!walk.jump_table(addr, function)) return;
        var at = addr;
        while (walk.image.word(at)) |value| : (at += 4) {
            if (value < function.addr or value - function.addr >= function.size) break;
            try out.append(walk.arena, value);
        }
    }

    /// Follows a formed address into a constant object, and through its words into the
    /// functions and constant objects they name.
    fn follow_object(walk: *Walk, addr: u32, from: Symbol) !void {
        var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
        var pending: std.ArrayList(Symbol) = .empty;
        const first = walk.image.constant_object(addr) orelse return;
        try pending.append(walk.arena, first);
        try seen.put(walk.arena, first.addr, {});
        while (pending.pop()) |object| {
            const bytes = walk.image.read(object.addr, object.size) orelse continue;
            var at = (4 - object.addr % 4) % 4;
            while (at + 4 <= bytes.len) : (at += 4) {
                const value = std.mem.readInt(u32, bytes[at..][0..4], .little);
                // Zero is a null pointer or a number, not the reset vector.
                if (value == 0) continue;
                if (walk.image.function_at(value)) |target| {
                    try walk.push(target, from, object.name, addr);
                } else if (walk.image.constant_object(value)) |inner| {
                    if ((try seen.getOrPut(walk.arena, inner.addr)).found_existing) continue;
                    try pending.append(walk.arena, inner);
                }
            }
        }
    }

    /// Whether `addr` starts a table of words that all lie inside `function`: a switch's
    /// jump table, outside any object symbol.
    fn jump_table(walk: *const Walk, addr: u32, function: Symbol) bool {
        var count: u32 = 0;
        while (walk.image.word(addr + 4 * count)) |value| : (count += 1) {
            if (value < function.addr or value - function.addr >= function.size) break;
        }
        return count != 0;
    }
};

const Decoded = struct {
    /// Targets of direct calls and jumps.
    calls: []const u32,
    /// Addresses formed from an upper part and a low part.
    addresses: []const u32,
    /// The indirect calls and jumps, each with the value that feeds it.
    sites: []const Site,
};

/// One indirect `jalr` or `jr`, other than a return.
const Site = struct {
    pc: u32,
    /// A jump (`rd` is `zero`), not a call.
    jump: bool,
    /// What the decode knows of the target, or null when it knows nothing.
    value: ?Value,
};

/// What the decode knows of a register's value on every path that reaches an instruction.
const Value = union(enum) {
    /// The upper part `lui` or `auipc` wrote.
    upper: u32,
    /// An address formed from an upper part, or a word loaded from a known address in a
    /// constant object.
    known: u32,
    /// An address in the table or object at this address, at an offset the decode does not
    /// know.
    indexed: u32,
    /// A word loaded from the table or object at this address, at an offset the decode does
    /// not know.
    element: u32,
};

/// One instruction, as far as the walk needs it.
const Insn = struct {
    len: u32,
    op: union(enum) {
        upper: struct { rd: u5, value: u32 },
        /// `addi`, a load, a store or `jalr`: an access at `rs1 + imm`. `rd` is written,
        /// except for a store. `load` is a word load; `load_narrow` a byte or halfword one.
        low: struct { rd: ?u5, rs1: u5, imm: u32, kind: enum { addi, load, load_narrow, store, jalr } },
        jal: struct { rd: u5, target: u32 },
        /// A conditional branch.
        branch: u32,
        /// `add` or `c.add`.
        add: struct { rd: u5, rs1: u5, rs2: u5 },
        /// `c.mv`.
        mv: struct { rd: u5, rs2: u5 },
        /// Any other instruction; the integer register it may write.
        other: ?u5,
        /// An encoding the decoder does not know; every tracked upper part is dropped.
        unknown,
    },
};

fn sext(value: u32, comptime bits: u5) u32 {
    const shift: u5 = 32 - @as(u6, bits);
    return @bitCast(@as(i32, @bitCast(value << shift)) >> shift);
}

fn decode(pc: u32, code: []const u8) ?Insn {
    if (code.len < 2) return null;
    const half: u32 = std.mem.readInt(u16, code[0..2], .little);
    if (half & 3 != 3) return decode_compressed(pc, half);
    if (code.len < 4) return null;
    const insn = std.mem.readInt(u32, code[0..4], .little);
    const rd: u5 = @truncate(insn >> 7);
    const rs1: u5 = @truncate(insn >> 15);
    const imm_i = sext(insn >> 20, 12);
    return .{ .len = 4, .op = switch (insn & 0x7f) {
        0x37 => .{ .upper = .{ .rd = rd, .value = insn & 0xfffff000 } },
        0x17 => .{ .upper = .{ .rd = rd, .value = pc +% (insn & 0xfffff000) } },
        0x6f => .{ .jal = .{ .rd = rd, .target = pc +% sext((insn >> 31) << 20 | ((insn >> 21) & 0x3ff) << 1 |
            ((insn >> 20) & 1) << 11 | ((insn >> 12) & 0xff) << 12, 21) } },
        0x67 => .{ .low = .{ .rd = rd, .rs1 = rs1, .imm = imm_i, .kind = .jalr } },
        0x03 => .{ .low = .{ .rd = rd, .rs1 = rs1, .imm = imm_i, .kind = if ((insn >> 12) & 7 == 2) .load else .load_narrow } },
        0x13 => if ((insn >> 12) & 7 == 0)
            .{ .low = .{ .rd = rd, .rs1 = rs1, .imm = imm_i, .kind = .addi } }
        else
            .{ .other = rd },
        0x23 => .{ .low = .{ .rd = null, .rs1 = rs1, .imm = sext((insn >> 25) << 5 | ((insn >> 7) & 31), 12), .kind = .store } },
        0x63 => .{ .branch = pc +% sext((insn >> 31) << 12 | ((insn >> 7) & 1) << 11 | ((insn >> 25) & 0x3f) << 5 |
            ((insn >> 8) & 0xf) << 1, 13) },
        0x33 => if (insn >> 25 == 0 and (insn >> 12) & 7 == 0)
            .{ .add = .{ .rd = rd, .rs1 = rs1, .rs2 = @truncate(insn >> 20) } }
        else
            .{ .other = rd },
        0x0f, 0x27, 0x07 => .{ .other = null },
        else => .{ .other = rd },
    } };
}

fn decode_compressed(pc: u32, half: u32) Insn {
    const funct3 = half >> 13;
    const rd_full: u5 = @truncate(half >> 7);
    const rs2_full: u5 = @truncate(half >> 2);
    const rd_short: u5 = @as(u5, @truncate((half >> 2) & 7)) + 8;
    const rs1_short: u5 = @as(u5, @truncate((half >> 7) & 7)) + 8;
    const cj = sext(((half >> 12) & 1) << 11 | ((half >> 11) & 1) << 4 | ((half >> 9) & 3) << 8 |
        ((half >> 8) & 1) << 10 | ((half >> 7) & 1) << 6 | ((half >> 6) & 1) << 7 |
        ((half >> 3) & 7) << 1 | ((half >> 2) & 1) << 5, 12);
    return .{
        .len = 2,
        .op = switch (half & 3) {
            0 => switch (funct3) {
                0 => .{ .other = rd_short }, // c.addi4spn
                2 => .{ .low = .{ .rd = rd_short, .rs1 = rs1_short, .kind = .load, .imm = ((half >> 10) & 7) << 3 |
                    ((half >> 6) & 1) << 2 | ((half >> 5) & 1) << 6 } }, // c.lw
                3, 7 => .{ .other = null }, // c.flw, c.fsw
                6 => .{ .low = .{ .rd = null, .rs1 = rs1_short, .kind = .store, .imm = ((half >> 10) & 7) << 3 |
                    ((half >> 6) & 1) << 2 | ((half >> 5) & 1) << 6 } }, // c.sw
                else => .unknown,
            },
            1 => switch (funct3) {
                0 => .{ .low = .{ .rd = rd_full, .rs1 = rd_full, .kind = .addi, .imm = sext(((half >> 12) & 1) << 5 | ((half >> 2) & 31), 6) } },
                1 => .{ .jal = .{ .rd = 1, .target = pc +% cj } }, // c.jal
                2 => .{ .other = rd_full }, // c.li
                3 => if (rd_full == 2)
                    .{ .other = 2 } // c.addi16sp
                else
                    .{ .upper = .{ .rd = rd_full, .value = sext(((half >> 12) & 1) << 17 | ((half >> 2) & 31) << 12, 18) } }, // c.lui
                4 => .{ .other = rs1_short }, // c.srli, c.srai, c.andi, c.sub, c.xor, c.or, c.and
                5 => .{ .jal = .{ .rd = 0, .target = pc +% cj } }, // c.j
                6, 7 => .{ .branch = pc +% sext(((half >> 12) & 1) << 8 | ((half >> 10) & 3) << 3 |
                    ((half >> 5) & 3) << 6 | ((half >> 3) & 3) << 1 | ((half >> 2) & 1) << 5, 9) }, // c.beqz, c.bnez
                else => unreachable,
            },
            2 => switch (funct3) {
                0, 2 => .{ .other = rd_full }, // c.slli, c.lwsp
                3, 7 => .{ .other = null }, // c.flwsp, c.fswsp
                4 => if (half & 0x1000 == 0)
                    if (rs2_full == 0)
                        .{ .low = .{ .rd = 0, .rs1 = rd_full, .imm = 0, .kind = .jalr } } // c.jr
                    else
                        .{ .mv = .{ .rd = rd_full, .rs2 = rs2_full } } // c.mv
                else if (rs2_full == 0)
                    if (rd_full == 0)
                        .{ .other = null } // c.ebreak
                    else
                        .{ .low = .{ .rd = 1, .rs1 = rd_full, .imm = 0, .kind = .jalr } } // c.jalr
                else
                    .{ .add = .{ .rd = rd_full, .rs1 = rd_full, .rs2 = rs2_full } }, // c.add
                6 => .{ .low = .{ .rd = null, .rs1 = 2, .imm = 0, .kind = .store } }, // c.swsp
                else => .unknown,
            },
            else => unreachable,
        },
    };
}

/// Decodes a function's calls, formed addresses and indirect transfers. For the calls and
/// addresses, an upper part stays tracked in its register until the register is written
/// again. For the indirect transfers, each register's `Value` holds only what is true on
/// every path that reaches the instruction: it is dropped at every join point (the target
/// of a branch or a jump inside the function, an entry of `table_entries`, and the
/// instruction after an unconditional jump), and a call drops the registers the calling
/// convention lets its callee change.
fn decode_function(arena: std.mem.Allocator, image: Image, addr: u32, code: []const u8, table_entries: []const u32) !Decoded {
    var joins: std.AutoHashMapUnmanaged(u32, void) = .empty;
    for (table_entries) |entry| try joins.put(arena, entry, {});
    var at: u32 = 0;
    while (decode(addr + at, code[at..])) |insn| : (at += insn.len) {
        const target = switch (insn.op) {
            .jal => |j| j.target,
            .branch => |t| t,
            else => continue,
        };
        if (target >= addr and target - addr < code.len) try joins.put(arena, target, {});
    }

    var calls: std.ArrayList(u32) = .empty;
    var addresses: std.ArrayList(u32) = .empty;
    var sites: std.ArrayList(Site) = .empty;
    var upper: [32]?u32 = @splat(null);
    var values: [32]?Value = @splat(null);
    var after_jump = false;
    at = 0;
    while (decode(addr + at, code[at..])) |insn| : (at += insn.len) {
        const pc = addr + at;
        if (after_jump or joins.contains(pc)) values = @splat(null);
        after_jump = false;
        switch (insn.op) {
            .upper => |u| {
                if (u.rd != 0) upper[u.rd] = u.value;
                values[u.rd] = .{ .upper = u.value };
            },
            .low => |l| {
                const base = if (l.rs1 == 0) null else upper[l.rs1];
                if (base) |value| {
                    const target = value +% l.imm;
                    if (l.kind == .jalr) try calls.append(arena, target) else try addresses.append(arena, target);
                }
                const source = if (l.rs1 == 0) null else values[l.rs1];
                switch (l.kind) {
                    .addi => values[l.rd.?] = if (source) |v| switch (v) {
                        .upper => |u| .{ .known = u +% l.imm },
                        .known => |x| .{ .known = x +% l.imm },
                        .indexed => |b| .{ .indexed = b },
                        .element => null,
                    } else null,
                    .load => values[l.rd.?] = if (source) |v| switch (v) {
                        .upper => |u| load_known(image, u +% l.imm),
                        .known => |x| load_known(image, x +% l.imm),
                        .indexed => |b| .{ .element = b },
                        .element => null,
                    } else null,
                    .load_narrow => values[l.rd.?] = null,
                    .store => {},
                    .jalr => {
                        const direct = if (source) |v| v == .upper and base != null else false;
                        const ret = l.rd == 0 and l.rs1 == 1 and l.imm == 0 and source == null;
                        if (!direct and !ret) try sites.append(arena, .{
                            .pc = pc,
                            .jump = l.rd == 0,
                            .value = if (source) |v| switch (v) {
                                .known => |x| .{ .known = x +% l.imm },
                                .element, .indexed => if (l.imm == 0) v else null,
                                .upper => null,
                            } else null,
                        });
                        if (l.rd == 0) after_jump = true else drop_caller_saved(&values);
                        values[l.rd.?] = null;
                    },
                }
                if (l.rd) |rd| upper[rd] = null;
            },
            .jal => |j| {
                try calls.append(arena, j.target);
                upper[j.rd] = null;
                if (j.rd == 0) after_jump = true else drop_caller_saved(&values);
                values[j.rd] = null;
            },
            // A branch out of the function is a call the walk follows.
            .branch => |target| try calls.append(arena, target),
            .add => |a| {
                upper[a.rd] = null;
                const lhs = if (a.rs1 == 0) null else values[a.rs1];
                const rhs = if (a.rs2 == 0) null else values[a.rs2];
                values[a.rd] = if (a.rs2 == 0)
                    lhs
                else if (a.rs1 == 0)
                    rhs
                else if (rhs == null) indexed(lhs) else if (lhs == null) indexed(rhs) else null;
            },
            .mv => |m| {
                upper[m.rd] = null;
                values[m.rd] = if (m.rs2 == 0) null else values[m.rs2];
            },
            .other => |rd| if (rd) |r| {
                upper[r] = null;
                values[r] = null;
            },
            .unknown => {
                upper = @splat(null);
                values = @splat(null);
            },
        }
        upper[0] = null;
        values[0] = null;
    }
    return .{ .calls = calls.items, .addresses = addresses.items, .sites = sites.items };
}

/// An address plus an index the decode does not know.
fn indexed(value: ?Value) ?Value {
    const v = value orelse return null;
    return switch (v) {
        .known, .indexed => |b| .{ .indexed = b },
        .upper, .element => null,
    };
}

/// The word loaded from `addr`: its value when it lies inside a constant object, and
/// otherwise, in read-only memory outside any object, a word of the table there (a switch's
/// table has no symbol).
fn load_known(image: Image, addr: u32) ?Value {
    if (image.constant_object(addr)) |object| {
        if (addr - object.addr + 4 > object.size) return null;
        return .{ .known = image.word(addr) orelse return null };
    }
    if (Image.containing(image.objects, addr) != null) return null;
    const section = image.section_at(addr) orelse return null;
    return if (section.bits and !section.writable) .{ .element = addr } else null;
}

/// The registers a callee may change: ra, t0-t6 and a0-a7 (RISC-V psABI, integer calling
/// convention).
fn drop_caller_saved(values: *[32]?Value) void {
    for ([_]u5{ 1, 5, 6, 7, 10, 11, 12, 13, 14, 15, 16, 17, 28, 29, 30, 31 }) |r| values[r] = null;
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
    var functions: std.ArrayList(Symbol) = .empty;
    var objects: std.ArrayList(Symbol) = .empty;
    var all: std.ArrayList(Symbol) = .empty;
    var has_table = false;
    for (headers.items) |shdr| {
        if (shdr.sh_flags & elf.SHF_ALLOC != 0 and shdr.sh_size != 0) {
            try sections.append(arena, .{
                .name = std.mem.sliceTo(section_names[shdr.sh_name..], 0),
                .addr = @intCast(shdr.sh_addr),
                .size = @intCast(shdr.sh_size),
                .offset = @intCast(shdr.sh_offset),
                .bits = shdr.sh_type != elf.SHT_NOBITS,
                .code = shdr.sh_flags & elf.SHF_EXECINSTR != 0,
                .writable = shdr.sh_flags & elf.SHF_WRITE != 0,
            });
        }
        if (shdr.sh_type != elf.SHT_SYMTAB) continue;
        has_table = true;
        const strings = headers.items[shdr.sh_link];
        const names = bytes[@intCast(strings.sh_offset)..][0..@intCast(strings.sh_size)];
        const count: usize = @intCast(shdr.sh_size / @sizeOf(elf.Elf32.Sym));
        var table = std.Io.Reader.fixed(bytes[@intCast(shdr.sh_offset)..][0..@intCast(shdr.sh_size)]);
        for (0..count) |_| {
            const symbol = try table.takeStruct(elf.Elf32.Sym, .little);
            if (symbol.shndx == elf.SHN_UNDEF) continue;
            const item: Symbol = .{ .name = std.mem.sliceTo(names[symbol.name..], 0), .addr = symbol.value, .size = symbol.size };
            try all.append(arena, item);
            if (symbol.size == 0) continue;
            switch (symbol.info.type) {
                .FUNC => try functions.append(arena, item),
                .OBJECT => try objects.append(arena, item),
                else => {},
            }
        }
    }
    if (!has_table) return error.MissingSymbolTable;
    const by_address = struct {
        fn less(_: void, a: Symbol, b: Symbol) bool {
            return a.addr < b.addr;
        }
    }.less;
    std.mem.sort(Symbol, functions.items, {}, by_address);
    std.mem.sort(Symbol, objects.items, {}, by_address);
    return .{ .bytes = bytes, .sections = sections.items, .functions = functions.items, .objects = objects.items, .all = all.items };
}

// --- Tests: synthetic images ---

/// A synthetic RV32 image: one `.text` section at 0 holding the vector table, code and
/// read-only data, a `.data` section, and a symbol table.
const TestImage = struct {
    const text_size = 0x1000;
    const data_addr = 0x2000_0000;
    /// The placed group of every test image.
    const low = 0x100;
    const high = 0x400;

    text: [text_size]u8 = @splat(0),
    data: [0x40]u8 = @splat(0),
    symbols: std.ArrayList(TestSymbol) = .empty,
    symbol_table: bool = true,

    const TestSymbol = struct { name: []const u8, addr: u32, size: u32, kind: enum { func, object, notype }, data: bool = false };

    /// A USBD image: the brackets, the vector table with `handler` on vectors 35 and 36,
    /// and `ch32v_usbd_roots` at 0x900 holding `roots`.
    fn usbd(arena: std.mem.Allocator, handler: u32, roots: []const u32) !TestImage {
        var image: TestImage = .{};
        try image.symbol(arena, "ch32v_usbd_placed_start", low, 0, .notype);
        try image.symbol(arena, "ch32v_usbd_placed_end", high, 0, .notype);
        try image.symbol(arena, "vector_table", 4, 4 * 36, .object);
        for (gate_vectors) |vector| image.put_word(4 + 4 * (vector - 1), handler);
        try image.symbol(arena, "ch32v_usbd_roots", 0x900, @intCast(4 * roots.len), .object);
        for (roots, 0..) |root, i| image.put_word(0x900 + 4 * @as(u32, @intCast(i)), root);
        return image;
    }

    fn symbol(image: *TestImage, arena: std.mem.Allocator, name: []const u8, addr: u32, size: u32, kind: @FieldType(TestSymbol, "kind")) !void {
        try image.symbols.append(arena, .{ .name = name, .addr = addr, .size = size, .kind = kind, .data = addr >= data_addr });
    }

    /// A function at `addr` made of `code`, each entry a 16- or 32-bit instruction.
    fn function(image: *TestImage, arena: std.mem.Allocator, name: []const u8, addr: u32, code: []const Code) !void {
        var at = addr;
        for (code) |insn| switch (insn) {
            .c => |half| {
                image.put(at, std.mem.asBytes(&std.mem.nativeToLittle(u16, half)));
                at += 2;
            },
            .w => |word| {
                image.put_word(at, word);
                at += 4;
            },
        };
        try image.symbol(arena, name, addr, at - addr, .func);
    }

    fn put(image: *TestImage, addr: u32, bytes: []const u8) void {
        if (addr >= data_addr) @memcpy(image.data[addr - data_addr ..][0..bytes.len], bytes) else @memcpy(image.text[addr..][0..bytes.len], bytes);
    }

    fn put_word(image: *TestImage, addr: u32, value: u32) void {
        image.put(addr, std.mem.asBytes(&std.mem.nativeToLittle(u32, value)));
    }

    /// The image as ELF bytes.
    fn elf_bytes(image: *const TestImage, arena: std.mem.Allocator) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        try out.appendNTimes(arena, 0, 52);
        const text_off = out.items.len;
        try out.appendSlice(arena, &image.text);
        const data_off = out.items.len;
        try out.appendSlice(arena, &image.data);

        var strtab: std.ArrayList(u8) = .empty;
        try strtab.append(arena, 0);
        var symtab: std.ArrayList(u8) = .empty;
        try symtab.appendNTimes(arena, 0, 16);
        for (image.symbols.items) |sym| {
            const name: u32 = @intCast(strtab.items.len);
            try strtab.appendSlice(arena, sym.name);
            try strtab.append(arena, 0);
            const kind: u8 = switch (sym.kind) {
                .func => 2,
                .object => 1,
                .notype => 0,
            };
            try append_int(arena, &symtab, u32, name);
            try append_int(arena, &symtab, u32, sym.addr);
            try append_int(arena, &symtab, u32, sym.size);
            try symtab.append(arena, 1 << 4 | kind);
            try symtab.append(arena, 0);
            try append_int(arena, &symtab, u16, if (sym.data) 2 else 1);
        }
        const symtab_off = out.items.len;
        if (image.symbol_table) try out.appendSlice(arena, symtab.items);
        const strtab_off = out.items.len;
        try out.appendSlice(arena, strtab.items);
        const shstrtab = "\x00.text\x00.data\x00.symtab\x00.strtab\x00.shstrtab\x00";
        const shstrtab_off = out.items.len;
        try out.appendSlice(arena, shstrtab);
        while (out.items.len % 4 != 0) try out.append(arena, 0);
        const shoff = out.items.len;

        const Header = struct { name: u32, type: u32, flags: u32, addr: u32, offset: usize, size: usize, link: u32 = 0, entsize: u32 = 0 };
        const headers = [_]Header{
            .{ .name = 0, .type = 0, .flags = 0, .addr = 0, .offset = 0, .size = 0 },
            .{ .name = 1, .type = 1, .flags = 0x6, .addr = 0, .offset = text_off, .size = image.text.len },
            .{ .name = 7, .type = 1, .flags = 0x3, .addr = data_addr, .offset = data_off, .size = image.data.len },
            if (image.symbol_table)
                .{ .name = 13, .type = 2, .flags = 0, .addr = 0, .offset = symtab_off, .size = symtab.items.len, .link = 4, .entsize = 16 }
            else
                .{ .name = 13, .type = 1, .flags = 0, .addr = 0, .offset = symtab_off, .size = 0 },
            .{ .name = 21, .type = 3, .flags = 0, .addr = 0, .offset = strtab_off, .size = strtab.items.len },
            .{ .name = 29, .type = 3, .flags = 0, .addr = 0, .offset = shstrtab_off, .size = shstrtab.len },
        };
        for (headers) |h| {
            try append_int(arena, &out, u32, h.name);
            try append_int(arena, &out, u32, h.type);
            try append_int(arena, &out, u32, h.flags);
            try append_int(arena, &out, u32, h.addr);
            try append_int(arena, &out, u32, @intCast(h.offset));
            try append_int(arena, &out, u32, @intCast(h.size));
            try append_int(arena, &out, u32, h.link);
            try append_int(arena, &out, u32, 0);
            try append_int(arena, &out, u32, 4);
            try append_int(arena, &out, u32, h.entsize);
        }

        const header = out.items[0..52];
        @memcpy(header[0..7], "\x7fELF\x01\x01\x01");
        std.mem.writeInt(u16, header[16..18], 2, .little); // ET_EXEC
        std.mem.writeInt(u16, header[18..20], 243, .little); // EM_RISCV
        std.mem.writeInt(u32, header[20..24], 1, .little);
        std.mem.writeInt(u32, header[32..36], @intCast(shoff), .little);
        std.mem.writeInt(u16, header[40..42], 52, .little);
        std.mem.writeInt(u16, header[42..44], 32, .little);
        std.mem.writeInt(u16, header[46..48], 40, .little);
        std.mem.writeInt(u16, header[48..50], headers.len, .little);
        std.mem.writeInt(u16, header[50..52], 5, .little);
        return out.items;
    }

    fn append_int(arena: std.mem.Allocator, out: *std.ArrayList(u8), comptime T: type, value: T) !void {
        var buf: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &buf, value, .little);
        try out.appendSlice(arena, &buf);
    }

    /// The failures the check reports on this image.
    fn failures(image: *const TestImage, arena: std.mem.Allocator) ![]const []const u8 {
        var report: Report = .{ .arena = arena };
        try check(arena, try image.elf_bytes(arena), &report);
        return report.lines.items;
    }
};

const Code = union(enum) { c: u16, w: u32 };

/// Instruction encoders for the fixtures. Registers: ra = 1, t1 = 6, a0 = 10, a1 = 11.
const rv = struct {
    const ret: Code = .{ .c = 0x8082 };

    fn jal(rd: u5, pc: u32, target: u32) Code {
        const off = target -% pc;
        return .{ .w = (off >> 20 & 1) << 31 | (off >> 1 & 0x3ff) << 21 | (off >> 11 & 1) << 20 |
            (off >> 12 & 0xff) << 12 | @as(u32, rd) << 7 | 0x6f };
    }

    fn c_jal(pc: u32, target: u32) Code {
        const off = target -% pc;
        return .{ .c = @intCast((off >> 11 & 1) << 12 | (off >> 4 & 1) << 11 | (off >> 8 & 3) << 9 |
            (off >> 10 & 1) << 8 | (off >> 6 & 1) << 7 | (off >> 7 & 1) << 6 | (off >> 1 & 7) << 3 |
            (off >> 5 & 1) << 2 | 1 << 13 | 1) };
    }

    /// `auipc rd` and the low part for `target`, the pair split as the assembler splits it.
    fn hi_lo(pc: u32, target: u32) struct { hi: u32, lo: u32 } {
        const off = target -% pc;
        const lo = off & 0xfff;
        return .{ .hi = (off +% 0x800) & 0xfffff000, .lo = lo };
    }

    fn auipc(rd: u5, hi: u32) Code {
        return .{ .w = hi | @as(u32, rd) << 7 | 0x17 };
    }

    fn lui(rd: u5, value: u32) Code {
        return .{ .w = ((value +% 0x800) & 0xfffff000) | @as(u32, rd) << 7 | 0x37 };
    }

    fn addi(rd: u5, rs1: u5, imm: u32) Code {
        return .{ .w = (imm & 0xfff) << 20 | @as(u32, rs1) << 15 | @as(u32, rd) << 7 | 0x13 };
    }

    fn lw(rd: u5, rs1: u5, imm: u32) Code {
        return .{ .w = (imm & 0xfff) << 20 | @as(u32, rs1) << 15 | 2 << 12 | @as(u32, rd) << 7 | 0x03 };
    }

    fn jalr(rd: u5, rs1: u5, imm: u32) Code {
        return .{ .w = (imm & 0xfff) << 20 | @as(u32, rs1) << 15 | @as(u32, rd) << 7 | 0x67 };
    }

    /// `c.jalr rs1`.
    fn c_jalr(rs1: u5) Code {
        return .{ .c = 0x9002 | @as(u16, rs1) << 7 };
    }

    /// `c.jr rs1`.
    fn c_jr(rs1: u5) Code {
        return .{ .c = 0x8002 | @as(u16, rs1) << 7 };
    }

    /// `c.add rd, rs2`.
    fn c_add(rd: u5, rs2: u5) Code {
        return .{ .c = 0x9002 | @as(u16, rd) << 7 | @as(u16, rs2) << 2 };
    }

    /// `c.beqz rs1, target`, for rs1 in s0-a5.
    fn c_beqz(rs1: u5, pc: u32, target: u32) Code {
        const off = target -% pc;
        return .{ .c = @intCast(6 << 13 | (off >> 8 & 1) << 12 | (off >> 3 & 3) << 10 | @as(u32, rs1 - 8) << 7 |
            (off >> 6 & 3) << 5 | (off >> 1 & 3) << 3 | (off >> 5 & 1) << 2 | 1) };
    }

    /// The `auipc ra` and `jalr ra` call of `target` from `pc`.
    fn call(pc: u32, target: u32) [2]Code {
        const split = hi_lo(pc, target);
        return .{ auipc(1, split.hi), jalr(1, 1, split.lo) };
    }
};

fn expect_failures(failures: []const []const u8, expected: []const []const u8) !void {
    errdefer for (failures) |line| std.debug.print("failure: {s}\n", .{line});
    try std.testing.expectEqual(expected.len, failures.len);
    for (expected, failures) |text, line| {
        if (std.mem.indexOf(u8, line, text) == null) return error.TestUnexpectedFailureText;
    }
}

fn test_arena() std.heap.ArenaAllocator {
    return .init(std.testing.allocator);
}

test "CH32V USBD placement check passes the placed image" {
    var arena_state = test_arena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var image: TestImage = try .usbd(arena, 0x100, &.{0x120});
    try image.function(arena, "irq_share.handler", 0x100, &(rv.call(0x100, 0x140) ++ .{rv.ret}));
    try image.function(arena, "usbd.T.ep_writev", 0x120, &.{ rv.jal(1, 0x120, 0x140), rv.ret });
    try image.function(arena, "usbd.T.gate_service", 0x140, &.{rv.ret});
    try expect_failures(try image.failures(arena), &.{});
}

test "CH32V USBD placement check fails on a callee outside the placed group" {
    var arena_state = test_arena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var image: TestImage = try .usbd(arena, 0x100, &.{});
    try image.function(arena, "irq_share.handler", 0x100, &.{ rv.jal(1, 0x100, 0xa00), rv.ret });
    // Past the image's R0WAIT, as behind a loader.
    try image.function(arena, "app.hook", 0xa00, &.{rv.ret});
    try expect_failures(try image.failures(arena), &.{"app.hook at 0xa00 is on the USBD path outside the placed group [0x100, 0x400)\n    called from irq_share.handler"});
}

test "CH32V USBD placement check fails on a callee inside R0WAIT but outside the group" {
    var arena_state = test_arena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var image: TestImage = try .usbd(arena, 0x100, &.{});
    // The test image has no R0WAIT bound: the group is the bound, as on a stock V203 layout
    // whose flash region is all R0WAIT.
    try image.function(arena, "irq_share.handler", 0x100, &.{ rv.jal(1, 0x100, 0x400), rv.ret });
    try image.function(arena, "app.hook", 0x400, &.{rv.ret});
    try expect_failures(try image.failures(arena), &.{"app.hook at 0x400 is on the USBD path"});
}

test "CH32V USBD placement check follows an auipc and jalr call" {
    var arena_state = test_arena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var image: TestImage = try .usbd(arena, 0x100, &.{});
    const split = rv.hi_lo(0x100, 0xa04);
    // A tail call through t1, as the compiler emits one.
    try image.function(arena, "irq_share.handler", 0x100, &.{ rv.auipc(6, split.hi), rv.jalr(0, 6, split.lo) });
    try image.function(arena, "pad", 0xa00, &.{ rv.ret, rv.ret });
    try image.function(arena, "app.far", 0xa04, &.{rv.ret});
    try expect_failures(try image.failures(arena), &.{"app.far at 0xa04"});
}

test "CH32V USBD placement check follows a compressed call" {
    var arena_state = test_arena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var image: TestImage = try .usbd(arena, 0x100, &.{});
    try image.function(arena, "irq_share.handler", 0x100, &.{ rv.c_jal(0x100, 0x500), rv.ret });
    try image.function(arena, "app.near", 0x500, &.{rv.ret});
    try expect_failures(try image.failures(arena), &.{"app.near at 0x500"});
}

test "CH32V USBD placement check follows an address formed and called" {
    var arena_state = test_arena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var image: TestImage = try .usbd(arena, 0x100, &.{});
    // lui and addi form the address, which a register call takes: the call is resolved.
    try image.function(arena, "irq_share.handler", 0x100, &.{ rv.lui(10, 0x5f0), rv.addi(10, 10, 0x5f0), rv.c_jalr(10), rv.ret });
    try image.function(arena, "app.callback", 0x5f0, &.{rv.ret});
    try expect_failures(try image.failures(arena), &.{"app.callback at 0x5f0"});
}

test "CH32V USBD placement check follows a table bound at compile time" {
    var arena_state = test_arena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var image: TestImage = try .usbd(arena, 0x100, &.{});
    // A constant table of two pointers: one to a function, one to an inner table.
    try image.symbol(arena, "drivers", 0xa00, 8, .object);
    image.put_word(0xa00, 0x200);
    image.put_word(0xa04, 0xa10);
    try image.symbol(arena, "inner", 0xa10, 4, .object);
    image.put_word(0xa10, 0x600);
    try image.function(arena, "irq_share.handler", 0x100, &.{ rv.lui(10, 0xa00), rv.lw(11, 10, 0xa00), rv.c_jalr(11), rv.ret });
    try image.function(arena, "core.usb.on_setup", 0x200, &.{rv.ret});
    try image.function(arena, "app.on_setup", 0x600, &.{rv.ret});
    try expect_failures(try image.failures(arena), &.{"app.on_setup at 0x600"});
}

test "CH32V USBD placement check accepts a switch jump table" {
    var arena_state = test_arena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var image: TestImage = try .usbd(arena, 0x100, &.{});
    // An anonymous table whose words all lie inside the function: no list entry needed.
    image.put_word(0xa00, 0x10e);
    image.put_word(0xa04, 0x110);
    try image.function(arena, "irq_share.handler", 0x100, &.{
        rv.lui(10, 0xa00), rv.addi(10, 10, 0xa00), rv.lw(10, 10, 0), rv.c_jr(10), rv.ret, rv.ret, rv.ret,
    });
    try expect_failures(try image.failures(arena), &.{});
}

test "CH32V USBD placement check fails on an unlisted indirect call" {
    var arena_state = test_arena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var image: TestImage = try .usbd(arena, 0x100, &.{});
    // A pointer loaded from run-time state: nothing the function forms names its target.
    try image.function(arena, "irq_share.handler", 0x100, &.{ rv.lw(11, 10, 0), rv.c_jalr(11), rv.ret });
    try expect_failures(try image.failures(arena), &.{"irq_share.handler at 0x100 makes an indirect call that the check cannot resolve"});
}

test "CH32V USBD placement check fails on an unrelated indirect call beside a resolved one" {
    var arena_state = test_arena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var image: TestImage = try .usbd(arena, 0x100, &.{});
    try image.symbol(arena, "vtable", 0xa00, 4, .object);
    image.put_word(0xa00, 0x200);
    // A call through the known vtable, then one through a pointer loaded from run-time state.
    try image.function(arena, "irq_share.handler", 0x100, &.{
        rv.lui(10, 0xa00), rv.lw(11, 10, 0xa00), rv.c_jalr(11), rv.lw(11, 8, 0), rv.c_jalr(11), rv.ret,
    });
    try image.function(arena, "usbd.T.on_setup", 0x200, &.{rv.ret});
    try expect_failures(try image.failures(arena), &.{"irq_share.handler at 0x100 makes an indirect call that the check cannot resolve, at 0x10e"});
}

test "CH32V USBD placement check fails on an unrelated indirect jump beside a switch table" {
    var arena_state = test_arena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var image: TestImage = try .usbd(arena, 0x100, &.{});
    // The switch's table indexed by a1, as the compiler emits it, and a second case that
    // jumps through a pointer loaded from run-time state.
    image.put_word(0xa00, 0x110);
    image.put_word(0xa04, 0x112);
    try image.function(arena, "irq_share.handler", 0x100, &.{
        rv.lui(10, 0xa00), rv.addi(10, 10, 0xa00), rv.c_add(10, 11), rv.lw(10, 10, 0), rv.c_jr(10),
        rv.ret,            rv.lw(12, 8, 0),        rv.c_jr(12),
    });
    try expect_failures(try image.failures(arena), &.{"irq_share.handler at 0x100 makes an indirect jump that the check cannot resolve, at 0x116"});
}

test "CH32V USBD placement check fails on an indirect call whose value one path does not form" {
    var arena_state = test_arena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var image: TestImage = try .usbd(arena, 0x100, &.{});
    try image.symbol(arena, "vtable", 0xa00, 4, .object);
    image.put_word(0xa00, 0x200);
    // The branch skips the load, so a1 at the call is the caller's on that path.
    try image.function(arena, "irq_share.handler", 0x100, &.{
        rv.c_beqz(12, 0x100, 0x10a), rv.lui(10, 0xa00), rv.lw(11, 10, 0xa00), rv.c_jalr(11), rv.ret,
    });
    try image.function(arena, "usbd.T.on_setup", 0x200, &.{rv.ret});
    try expect_failures(try image.failures(arena), &.{"irq_share.handler at 0x100 makes an indirect call that the check cannot resolve, at 0x10a"});

    // Without the branch the same call is resolved.
    var straight: TestImage = try .usbd(arena, 0x100, &.{});
    try straight.symbol(arena, "vtable", 0xa00, 4, .object);
    straight.put_word(0xa00, 0x200);
    try straight.function(arena, "irq_share.handler", 0x100, &.{ rv.lui(10, 0xa00), rv.lw(11, 10, 0xa00), rv.c_jalr(11), rv.ret });
    try straight.function(arena, "usbd.T.on_setup", 0x200, &.{rv.ret});
    try expect_failures(try straight.failures(arena), &.{});
}

test "CH32V USBD placement check drops a register a call may change" {
    var arena_state = test_arena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var image: TestImage = try .usbd(arena, 0x100, &.{});
    try image.symbol(arena, "vtable", 0xa00, 4, .object);
    image.put_word(0xa00, 0x200);
    // a1 holds the vtable entry before the call, not after it; s1 keeps it across.
    try image.function(arena, "irq_share.handler", 0x100, &.{
        rv.lui(10, 0xa00), rv.lw(11, 10, 0xa00), rv.lw(9, 10, 0xa00), rv.jal(1, 0x10c, 0x200), rv.c_jalr(9), rv.c_jalr(11), rv.ret,
    });
    try image.function(arena, "usbd.T.on_setup", 0x200, &.{rv.ret});
    try expect_failures(try image.failures(arena), &.{"irq_share.handler at 0x100 makes an indirect call that the check cannot resolve, at 0x112"});
}

test "CH32V USBD placement check walks the roots section from dispatch" {
    var arena_state = test_arena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var image: TestImage = try .usbd(arena, 0x100, &.{});
    try image.function(arena, "irq_share.handler", 0x100, &(rv.call(0x100, 0x120) ++ .{rv.ret}));
    try image.function(arena, "irq_share.dispatch", 0x120, &.{ rv.lw(11, 10, 0), rv.c_jalr(11), rv.ret });
    try image.function(arena, "usbd.gate_service", 0x140, &.{rv.ret});
    try image.function(arena, "can.Instance(.can1).dispatch", 0x700, &.{rv.ret});
    try image.symbol(arena, "ch32v_irq_share_root_usbd", 0x910, 4, .object);
    image.put_word(0x910, 0x140);
    // Both services are walked from the section: CAN1's lies outside the group.
    try image.symbol(arena, "ch32v_irq_share_root_can1", 0x914, 4, .object);
    image.put_word(0x914, 0x700);
    try expect_failures(try image.failures(arena), &.{"can.Instance(.can1).dispatch at 0x700"});

    // A word of the section that names no function's start: its target is missing.
    image.put_word(0x914, 0x142);
    try expect_failures(try image.failures(arena), &.{"root 0x142 in ch32v_irq_share_root_can1 is not the start of a function"});
}

/// A call through the interface's `vtable` field: the pointer loaded from the interface in
/// a0, an entry loaded from the table, and a register call. Nothing in it forms an address.
const vtable_call = [_]Code{ rv.lw(11, 10, 0), rv.lw(11, 11, 12), rv.c_jalr(11), rv.ret };

test "CH32V USBD placement check accepts a vtable call in a DeviceInterface method" {
    var arena_state = test_arena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The vtable's entries are roots in `ch32v_usbd_roots`, walked whatever calls them.
    var image: TestImage = try .usbd(arena, 0x100, &.{0x180});
    try image.function(arena, "irq_share.handler", 0x100, &(rv.call(0x100, 0x140) ++ .{rv.ret}));
    try image.function(arena, "core.usb.DeviceInterface.ep_open", 0x140, &vtable_call);
    try image.function(arena, "usbd.T.ep_open", 0x180, &.{rv.ret});
    try expect_failures(try image.failures(arena), &.{});
}

test "CH32V USBD placement check fails on a vtable call outside the DeviceInterface methods" {
    var arena_state = test_arena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The same call inlined into a DeviceController function and into a usbd function: the
    // list names neither, and neither forms a function's address. A method renamed by a
    // clone is off the list too: names are matched in full.
    for ([_][]const u8{
        "core.usb.DeviceController.Controller.process_set_config",
        "usbd.polled(.{ .x = 1 }).call_on_buffer__func_56",
        "core.usb.DeviceInterface.ep_open__func_7",
    }) |name| {
        var image: TestImage = try .usbd(arena, 0x100, &.{0x180});
        try image.function(arena, "irq_share.handler", 0x100, &(rv.call(0x100, 0x140) ++ .{rv.ret}));
        try image.function(arena, name, 0x140, &vtable_call);
        try image.function(arena, "usbd.T.ep_open", 0x180, &.{rv.ret});
        try expect_failures(try image.failures(arena), &.{
            try std.fmt.allocPrint(arena, "{s} at 0x140 makes an indirect call that the check cannot resolve", .{name}),
        });
    }
}

test "CH32V USBD placement check does not descend into an exit" {
    var arena_state = test_arena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var image: TestImage = try .usbd(arena, 0x100, &.{});
    try image.function(arena, "irq_share.handler", 0x100, &(rv.call(0x100, 0x800) ++ rv.call(0x108, 0x810) ++ .{rv.ret}));
    // A stop and a log call: anywhere, and their callees are off the path.
    try image.function(arena, "usbd.polled(.{ .x = 1 }).stop", 0x800, &.{ rv.jal(1, 0x800, 0x900 - 0x10), rv.ret });
    try image.function(arena, "log.scoped(.usb_dev).warn__func_12", 0x810, &.{ rv.jal(1, 0x810, 0x8f0), rv.ret });
    try image.function(arena, "usart.write", 0x8f0, &.{rv.ret});
    try expect_failures(try image.failures(arena), &.{});
}

test "CH32V USBD placement check accepts a function in .data" {
    var arena_state = test_arena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var image: TestImage = try .usbd(arena, TestImage.data_addr, &.{});
    try image.function(arena, "app.ram_handler", TestImage.data_addr, &.{rv.ret});
    try expect_failures(try image.failures(arena), &.{});
}

test "CH32V USBD placement check fails an image without a symbol table" {
    var arena_state = test_arena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var image: TestImage = .{ .symbol_table = false };
    try expect_failures(try image.failures(arena), &.{"the image has no symbol table"});
}

test "CH32V USBD placement check fails an image with the gate service and no roots" {
    var arena_state = test_arena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var image: TestImage = .{};
    try image.function(arena, "usbd.gate_service", 0x100, &.{rv.ret});
    try expect_failures(try image.failures(arena), &.{"the image links usbd.gate_service without ch32v_usbd_roots"});
}

test "CH32V placement check passes an image without USBD" {
    var arena_state = test_arena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var image: TestImage = .{};
    // Code anywhere, calls anywhere: no requirement.
    try image.function(arena, "main", 0x800, &.{ rv.lw(11, 10, 0), rv.c_jalr(11), rv.jal(1, 0x806, 0xa00), rv.ret });
    try image.function(arena, "app.far", 0xa00, &.{rv.ret});
    try expect_failures(try image.failures(arena), &.{});
}
