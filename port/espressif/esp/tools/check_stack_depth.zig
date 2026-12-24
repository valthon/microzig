//! Check that the deepest static call chain of a task fits the stack the port
//! gives it, from the linked ESP32-C3/C6/H2 image.
//!
//! usage: check-stack-depth <elf> <entry function> <stack bytes>
//!
//! The walk starts at the entry function. It adds up the stack pointer
//! adjustments of each function and follows direct calls and tail calls
//! (RV32IMAC). It finds the deepest chain that holds each function once; in a
//! call cycle too large to search it reports an upper bound of that chain. A
//! recursion that goes round more often is deeper than reported. Calls through
//! pointers, calls into ROM and interrupt entry are not seen: `reserve` covers
//! them. A direct call to anywhere else outside a function of known size is an
//! error, and one into the middle of a function counts as a call to it. Chains
//! into the fail-stop panics are left out, because they
//! stop the system.
const builtin = @import("builtin");
const std = @import("std");
const elf = std.elf;

/// Stack kept free below the deepest chain for what the walk does not see.
const reserve = 256;

/// Holds the internal ROM of every supported chip and nothing an image can
/// place code in (TRM, "System and Memory", address mapping).
const rom = struct {
    const start = 0x4000_0000;
    const end = 0x4006_0000;
};

const Function = struct { name: []const u8, addr: u32, size: u32, code: []const u8 };

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 4) return error.ExpectedElfEntryAndStackSize;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .limited(64 * 1024 * 1024));
    const stack_size = try std.fmt.parseInt(u32, args[3], 10);
    var graph: Graph = .{ .arena = arena, .functions = try load(arena, bytes) };
    const entry = for (graph.functions) |function| {
        if (std.mem.eql(u8, function.name, args[2])) break function;
    } else {
        std.log.err("{s}: no function {s}", .{ args[1], args[2] });
        return error.MissingEntry;
    };
    const chain = try graph.deepest(entry.addr);
    if (chain.depth + reserve <= stack_size) return;
    std.log.err("{s}: {s} needs {d} stack bytes and {d} in reserve, and has {d}", .{ args[1], args[2], chain.depth, reserve, stack_size });
    var link: ?*const Chain = chain;
    while (link) |item| : (link = item.next) std.log.err("  {d:>5} {s}", .{ item.frame, item.name });
    return error.StackTooSmall;
}

const Chain = struct { name: []const u8, frame: u32, depth: u32, next: ?*const Chain };

const Graph = struct {
    arena: std.mem.Allocator,
    /// Sorted by address. Aliases share an address.
    functions: []const Function,
    /// Search steps that one entry into a call cycle may take before the walk
    /// settles for an upper bound.
    budget: u32 = 1 << 20,
    nodes: std.AutoArrayHashMapUnmanaged(u32, Node) = .empty,
    stack: std.ArrayList(u32) = .empty,

    const Node = struct {
        name: []const u8,
        scan: Scan,
        /// Tarjan's discovery order and low link.
        order: u32,
        low: u32,
        /// The call cycle the function belongs to, named by one member's
        /// address. A function outside every cycle has one of its own.
        cycle: ?u32 = null,
        on_path: bool = false,
        /// The deepest chain that starts here. Set only from a whole search.
        chain: ?*const Chain = null,
    };

    /// The function that holds the code at `addr`.
    fn at(graph: *const Graph, addr: u32) ?Function {
        const end = std.sort.upperBound(Function, graph.functions, addr, struct {
            fn order(key: u32, function: Function) std.math.Order {
                return std.math.order(key, function.addr);
            }
        }.order);
        if (end == 0) return null;
        const function = graph.functions[end - 1];
        return if (addr - function.addr < function.size) function else null;
    }

    fn deepest(graph: *Graph, addr: u32) !*const Chain {
        if (graph.nodes.getPtr(addr) == null) try graph.find_cycles(addr);
        return graph.chain_from(addr);
    }

    /// Tarjan's strongly connected components: scan everything reachable from
    /// `addr` and name the call cycle of each function.
    fn find_cycles(graph: *Graph, addr: u32) !void {
        const function = graph.at(addr).?;
        const order: u32 = @intCast(graph.nodes.count());
        const scan = try scan_function(graph.arena, function);
        var edges: std.ArrayList(Edge) = .empty;
        for (scan.edges) |edge| {
            const target = graph.at(edge.target) orelse {
                if (edge.target >= rom.start and edge.target < rom.end) continue;
                if (!builtin.is_test) std.log.err("{s} calls 0x{x:0>8}, which is in no function of known size", .{ function.name, edge.target });
                return error.UnknownCallTarget;
            };
            if (!stops(target.name)) try edges.append(graph.arena, .{ .target = target.addr, .tail = edge.tail });
        }
        try graph.nodes.put(graph.arena, addr, .{ .name = function.name, .scan = .{ .frame = scan.frame, .edges = edges.items }, .order = order, .low = order });
        try graph.stack.append(graph.arena, addr);
        var low = order;
        for (edges.items) |edge| {
            if (graph.nodes.getPtr(edge.target)) |target| {
                if (target.cycle == null) low = @min(low, target.order);
            } else {
                try graph.find_cycles(edge.target);
                low = @min(low, graph.nodes.getPtr(edge.target).?.low);
            }
        }
        graph.nodes.getPtr(addr).?.low = low;
        if (low != order) return;
        while (true) {
            const member = graph.stack.pop().?;
            graph.nodes.getPtr(member).?.cycle = addr;
            if (member == addr) break;
        }
    }

    const Search = struct {
        /// Frames of the cycle that the path has not used, and the deepest
        /// chain that leaves the cycle: what the path can still gain.
        left: u32,
        exit: u32,
        steps: u32 = 0,
        path: std.ArrayList(u32) = .empty,
        best: u32 = 0,
        best_path: []const u32 = &.{},
        best_exit: ?*const Chain = null,
    };

    /// Calls that leave a cycle form no cycle, so their chains are shared.
    /// Inside a cycle the deepest chain depends on the path taken to it, so
    /// each entry into a cycle has a search of its own.
    fn chain_from(graph: *Graph, addr: u32) std.mem.Allocator.Error!*const Chain {
        const cycle = graph.nodes.getPtr(addr).?.cycle.?;
        if (graph.nodes.getPtr(addr).?.chain) |chain| return chain;
        var search: Search = .{ .left = 0, .exit = 0 };
        for (graph.nodes.values()) |node| {
            if (node.cycle.? != cycle) continue;
            search.left += node.scan.frame;
            for (node.scan.edges) |edge| {
                if (graph.nodes.getPtr(edge.target).?.cycle.? != cycle)
                    search.exit = @max(search.exit, (try graph.chain_from(edge.target)).depth);
            }
        }
        const bound = search.left + search.exit;
        try graph.extend_path(&search, addr, 0);
        const whole = search.steps < graph.budget;
        var chain = search.best_exit;
        var index = search.best_path.len;
        while (index > 0) {
            index -= 1;
            const node = graph.nodes.getPtr(search.best_path[index]).?;
            const link = try graph.arena.create(Chain);
            link.* = .{ .name = node.name, .frame = node.scan.frame, .depth = 0, .next = chain };
            chain = link;
        }
        const head = try graph.arena.create(Chain);
        head.* = chain.?.*;
        head.depth = if (whole) search.best else bound;
        graph.nodes.getPtr(addr).?.chain = head;
        return head;
    }

    /// `held` is the stack in use when the function at `addr` is entered.
    fn extend_path(graph: *Graph, search: *Search, addr: u32, held: u32) std.mem.Allocator.Error!void {
        search.steps += 1;
        if (search.best_path.len != 0 and (search.steps >= graph.budget or held + search.left + search.exit <= search.best)) return;
        const node = graph.nodes.getPtr(addr).?;
        const cycle = node.cycle.?;
        node.on_path = true;
        search.left -= node.scan.frame;
        try search.path.append(graph.arena, addr);
        defer {
            node.on_path = false;
            search.left += node.scan.frame;
            _ = search.path.pop();
        }
        try graph.record(search, held + node.scan.frame, null);
        for (node.scan.edges) |edge| {
            // A tail call has already released this function's frame.
            const depth = held + if (edge.tail) 0 else node.scan.frame;
            const target = graph.nodes.getPtr(edge.target).?;
            if (target.cycle.? != cycle) {
                try graph.record(search, depth + target.chain.?.depth, target.chain);
            } else if (!target.on_path) try graph.extend_path(search, edge.target, depth);
        }
    }

    fn record(graph: *Graph, search: *Search, depth: u32, exit: ?*const Chain) !void {
        if (depth <= search.best and search.best_path.len != 0) return;
        search.best = depth;
        search.best_path = try graph.arena.dupe(u32, search.path.items);
        search.best_exit = exit;
    }
};

/// Functions that end in a halt.
fn stops(name: []const u8) bool {
    for ([_][]const u8{ "debug.panic", "debug.FullPanic(", "debug.no_panic", "hal.radio.fatal." }) |prefix|
        if (std.mem.startsWith(u8, name, prefix)) return true;
    return std.mem.indexOf(u8, name, ".fail_snapshot") != null or std.mem.eql(u8, name, "hal.rtos.fail");
}

const Edge = struct { target: u32, tail: bool };
const Scan = struct { frame: u32, edges: []const Edge };

fn scan_function(arena: std.mem.Allocator, function: Function) !Scan {
    var edges: std.ArrayList(Edge) = .empty;
    var frame: u32 = 0;
    // Constants formed by LUI, ADDI and AUIPC, for large frames and far calls.
    // A call may change them, and code after a jump is reached from elsewhere.
    var values: [32]?u32 = @splat(null);
    var offset: u32 = 0;
    while (offset + 2 <= function.code.len) {
        const pc = function.addr + offset;
        const low = std.mem.readInt(u16, function.code[offset..][0..2], .little);
        const wide = low & 3 == 3;
        if (wide and offset + 4 > function.code.len) return error.TruncatedInstruction;
        const instruction = if (wide)
            decode(std.mem.readInt(u32, function.code[offset..][0..4], .little), pc)
        else
            decode_compressed(low, pc);
        offset += if (wide) 4 else 2;
        switch (instruction) {
            .other => |rd| values[rd] = null,
            .set => |set| values[set.rd] = set.value,
            .add_immediate => |add| {
                if (add.rd == 2 and add.rs == 2) {
                    if (add.value < 0) frame += @intCast(-add.value);
                } else values[add.rd] = if (values[add.rs]) |base| base +% @as(u32, @bitCast(add.value)) else null;
            },
            .adjust => |adjust| if (adjust.rd == 2) {
                const amount: i32 = @bitCast(values[adjust.rs] orelse return error.DynamicStackAdjustment);
                const change = if (adjust.subtract) -amount else amount;
                if (change < 0) frame += @intCast(-change);
            } else {
                values[adjust.rd] = null;
            },
            .jump => |jump| {
                const inside = jump.target -% function.addr < function.size;
                if (!inside or jump.target == function.addr)
                    try edges.append(arena, .{ .target = jump.target, .tail = !jump.links });
                if (!jump.conditional) values = @splat(null);
            },
            .jump_register => |jump| {
                if (values[jump.rs]) |base|
                    try edges.append(arena, .{ .target = base +% @as(u32, @bitCast(jump.value)), .tail = !jump.links });
                values = @splat(null);
            },
        }
        values[0] = 0;
    }
    return .{ .frame = frame, .edges = edges.items };
}

/// What the walk needs from an instruction. `other` names the register it
/// may write.
const Instruction = union(enum) {
    other: u5,
    set: struct { rd: u5, value: u32 },
    add_immediate: struct { rd: u5, rs: u5, value: i32 },
    /// ADD or SUB with the same first source and destination.
    adjust: struct { rd: u5, rs: u5, subtract: bool },
    jump: struct { target: u32, links: bool, conditional: bool = false },
    jump_register: struct { rs: u5, value: i32, links: bool },
};

/// The RISC-V Instruction Set Manual, Volume I, RV32I base formats.
fn decode(word: u32, pc: u32) Instruction {
    const rd: u5 = @truncate(word >> 7);
    const rs1: u5 = @truncate(word >> 15);
    const rs2: u5 = @truncate(word >> 20);
    const funct3: u3 = @truncate(word >> 12);
    const immediate = @as(i32, @bitCast(word)) >> 20;
    switch (@as(u7, @truncate(word))) {
        0x37 => return .{ .set = .{ .rd = rd, .value = word & 0xffff_f000 } },
        0x17 => return .{ .set = .{ .rd = rd, .value = pc +% (word & 0xffff_f000) } },
        0x13 => return if (funct3 == 0) .{ .add_immediate = .{ .rd = rd, .rs = rs1, .value = immediate } } else .{ .other = rd },
        0x33 => {
            const funct7 = word >> 25;
            if (funct3 != 0 or rs1 != rd or (funct7 != 0 and funct7 != 0x20)) return .{ .other = rd };
            return .{ .adjust = .{ .rd = rd, .rs = rs2, .subtract = funct7 != 0 } };
        },
        0x6f => {
            const bits = (word >> 31) << 20 | (word >> 12 & 0xff) << 12 | (word >> 20 & 1) << 11 | (word >> 21 & 0x3ff) << 1;
            return .{ .jump = .{ .target = pc +% extend(bits, 21), .links = rd != 0 } };
        },
        0x67 => return .{ .jump_register = .{ .rs = rs1, .value = immediate, .links = rd != 0 } },
        0x63 => {
            const bits = (word >> 31) << 12 | (word >> 7 & 1) << 11 | (word >> 25 & 0x3f) << 5 | (word >> 8 & 0xf) << 1;
            return .{ .jump = .{ .target = pc +% extend(bits, 13), .links = false, .conditional = true } };
        },
        // Stores and fences write no register.
        0x23, 0x0f => return .{ .other = 0 },
        else => return .{ .other = rd },
    }
}

/// The RISC-V Instruction Set Manual, Volume I, "C" extension, RV32C.
fn decode_compressed(half: u16, pc: u32) Instruction {
    const word: u32 = half;
    const rd: u5 = @truncate(word >> 7);
    const short_rd: u5 = @as(u5, 8) + @as(u3, @truncate(word >> 7));
    const short_rs2: u5 = @as(u5, 8) + @as(u3, @truncate(word >> 2));
    const small: i32 = @bitCast(extend((word >> 12 & 1) << 5 | (word >> 2 & 0x1f), 6));
    switch (@as(u5, @truncate((word & 3) << 3 | word >> 13))) {
        // C.ADDI4SPN, C.LW
        0b00_000, 0b00_010 => return .{ .other = short_rs2 },
        // C.ADDI
        0b01_000 => return .{ .add_immediate = .{ .rd = rd, .rs = rd, .value = small } },
        // C.JAL, C.J
        0b01_001, 0b01_101 => {
            const bits = (word >> 12 & 1) << 11 | (word >> 11 & 1) << 4 | (word >> 9 & 3) << 8 | (word >> 8 & 1) << 10 |
                (word >> 7 & 1) << 6 | (word >> 6 & 1) << 7 | (word >> 3 & 7) << 1 | (word >> 2 & 1) << 5;
            return .{ .jump = .{ .target = pc +% extend(bits, 12), .links = word >> 13 == 1 } };
        },
        // C.LI
        0b01_010 => return .{ .set = .{ .rd = rd, .value = @bitCast(small) } },
        // C.ADDI16SP, C.LUI
        0b01_011 => {
            if (rd != 2) return .{ .set = .{ .rd = rd, .value = @as(u32, @bitCast(small)) << 12 } };
            const bits = (word >> 12 & 1) << 9 | (word >> 6 & 1) << 4 | (word >> 5 & 1) << 6 | (word >> 3 & 3) << 7 | (word >> 2 & 1) << 5;
            return .{ .add_immediate = .{ .rd = 2, .rs = 2, .value = @bitCast(extend(bits, 10)) } };
        },
        // C.SRLI to C.AND
        0b01_100 => return .{ .other = short_rd },
        // C.BEQZ, C.BNEZ
        0b01_110, 0b01_111 => {
            const bits = (word >> 12 & 1) << 8 | (word >> 10 & 3) << 3 | (word >> 5 & 3) << 6 | (word >> 3 & 3) << 1 | (word >> 2 & 1) << 5;
            return .{ .jump = .{ .target = pc +% extend(bits, 9), .links = false, .conditional = true } };
        },
        // C.JR, C.MV, C.JALR, C.ADD
        0b10_100 => {
            const rs2: u5 = @truncate(word >> 2);
            const linked = word >> 12 & 1 != 0;
            if (rs2 == 0) return .{ .jump_register = .{ .rs = rd, .value = 0, .links = linked } };
            if (linked) return .{ .adjust = .{ .rd = rd, .rs = rs2, .subtract = false } };
            return .{ .add_immediate = .{ .rd = rd, .rs = rs2, .value = 0 } };
        },
        // C.SLLI, C.LWSP
        0b10_000, 0b10_010 => return .{ .other = rd },
        else => return .{ .other = 0 },
    }
}

fn extend(value: u32, comptime bits: u6) u32 {
    const shift = 32 - bits;
    return @bitCast(@as(i32, @bitCast(value << shift)) >> shift);
}

fn load(arena: std.mem.Allocator, bytes: []const u8) ![]const Function {
    var reader = std.Io.Reader.fixed(bytes);
    const header = try elf.Header.read(&reader);
    if (header.is_64 or header.machine != .RISCV or header.endian != .little) return error.ExpectedRiscv32Elf;
    var sections: std.ArrayList(elf.Elf64_Shdr) = .empty;
    var it = header.iterateSectionHeadersBuffer(bytes);
    while (try it.next()) |section| try sections.append(arena, section);

    var functions: std.ArrayList(Function) = .empty;
    for (sections.items) |table| {
        if (table.sh_type != elf.SHT_SYMTAB) continue;
        const strings = sections.items[table.sh_link];
        const names = bytes[@intCast(strings.sh_offset)..][0..@intCast(strings.sh_size)];
        var symbols = std.Io.Reader.fixed(bytes[@intCast(table.sh_offset)..][0..@intCast(table.sh_size)]);
        for (0..@intCast(table.sh_size / @sizeOf(elf.Elf32.Sym))) |_| {
            const symbol = try symbols.takeStruct(elf.Elf32.Sym, .little);
            if (symbol.info.type != .FUNC or symbol.size == 0 or symbol.shndx == 0 or symbol.shndx >= sections.items.len) continue;
            const section = sections.items[symbol.shndx];
            if (section.sh_type == elf.SHT_NOBITS) continue;
            const start = section.sh_offset + (symbol.value - section.sh_addr);
            try functions.append(arena, .{
                .name = std.mem.sliceTo(names[symbol.name..], 0),
                .addr = symbol.value,
                .size = symbol.size,
                .code = bytes[@intCast(start)..][0..symbol.size],
            });
        }
    }
    std.mem.sort(Function, functions.items, {}, struct {
        fn less(_: void, a: Function, b: Function) bool {
            return a.addr < b.addr;
        }
    }.less);
    return functions.items;
}

fn test_function(name: []const u8, addr: u32, code: []const u8) Function {
    return .{ .name = name, .addr = addr, .size = @intCast(code.len), .code = code };
}

test "a chain adds small and large frames and a tail call releases its caller's frame" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    // Assembled with riscv32-esp-elf-as -march=rv32imac.
    const root = [_]u8{
        0x01, 0x11, // c.addi sp, -32
        0xef, 0x00, 0xe0, 0x0f, // jal ra, 0x1100
        0x05, 0x61, // c.addi16sp sp, 32
        0x6f, 0x00, 0x80, 0x1f, // j 0x1200
    };
    const large = [_]u8{
        0x05, 0x65, // c.lui a0, 1
        0x13, 0x05, 0x05, 0x80, // addi a0, a0, -2048
        0x33, 0x01, 0xa1, 0x40, // sub sp, sp, a0
        0x82, 0x80, // c.jr ra
    };
    const tail = [_]u8{ 0x13, 0x01, 0x01, 0x80, 0x82, 0x80 }; // addi sp, sp, -2048; ret
    var graph: Graph = .{ .arena = arena_state.allocator(), .functions = &.{
        test_function("root", 0x1000, &root),
        test_function("large", 0x1100, &large),
        test_function("tail", 0x1200, &tail),
    } };
    const chain = try graph.deepest(0x1000);
    try std.testing.expectEqual(@as(u32, 32 + 2048), chain.depth);
    try std.testing.expectEqualStrings("large", chain.next.?.name);
    try std.testing.expectEqual(@as(u32, 2048), (try graph.deepest(0x1200)).depth);
}

test "a far call resolves through AUIPC and a fail-stop panic ends the walk" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const root = [_]u8{
        0x41, 0x11, // c.addi sp, -16
        0x97, 0x10, 0x00, 0x00, // auipc ra, 1
        0xe7, 0x80, 0xe0, 0xff, // jalr ra, -2(ra)
        0x82, 0x80,
    };
    const callee = [_]u8{ 0x39, 0x71, 0x82, 0x80 }; // c.addi16sp sp, -64; ret
    for ([_][]const u8{ "callee", "hal.radio.fatal.panic" }, [_]u32{ 80, 16 }) |name, depth| {
        var graph: Graph = .{ .arena = arena_state.allocator(), .functions = &.{
            test_function("root", 0x1000, &root),
            test_function(name, 0x2000, &callee),
        } };
        try std.testing.expectEqual(depth, (try graph.deepest(0x1000)).depth);
    }
}

/// A function that takes `frame` bytes with ADDI, then makes each call with JAL.
fn test_caller(arena: std.mem.Allocator, name: []const u8, addr: u32, frame: u32, calls: []const u32) !Function {
    var code: std.ArrayList(u8) = .empty;
    try code.appendSlice(arena, &std.mem.toBytes(std.mem.nativeToLittle(u32, (0 -% frame) << 20 | 2 << 15 | 2 << 7 | 0x13)));
    for (calls) |target| {
        const offset = target -% (addr + @as(u32, @intCast(code.items.len)));
        const word = (offset >> 20 & 1) << 31 | (offset >> 1 & 0x3ff) << 21 | (offset >> 11 & 1) << 20 | (offset >> 12 & 0xff) << 12 | 1 << 7 | 0x6f;
        try code.appendSlice(arena, &std.mem.toBytes(std.mem.nativeToLittle(u32, word)));
    }
    return test_function(name, addr, code.items);
}

fn expect_chain(expected: []const []const u8, chain: *const Chain) !void {
    var link: ?*const Chain = chain;
    for (expected) |name| {
        try std.testing.expectEqualStrings(name, link.?.name);
        link = link.?.next;
    }
    try std.testing.expect(link == null);
}

test "the deepest chain through a call cycle does not depend on the order of the calls" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][2]u32{ .{ 0x1100, 0x1200 }, .{ 0x1200, 0x1100 } }) |calls| {
        var graph: Graph = .{ .arena = arena, .functions = &.{
            try test_caller(arena, "root", 0x1000, 16, &calls),
            try test_caller(arena, "a", 0x1100, 16, &.{ 0x1200, 0x1300 }),
            try test_caller(arena, "b", 0x1200, 496, &.{0x1100}),
            try test_caller(arena, "big", 0x1300, 480, &.{}),
        } };
        const chain = try graph.deepest(0x1000);
        try std.testing.expectEqual(@as(u32, 1008), chain.depth);
        try expect_chain(&.{ "root", "b", "a", "big" }, chain);
    }
}

test "a chain goes through one call cycle into another" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var graph: Graph = .{ .arena = arena, .functions = &.{
        try test_caller(arena, "root", 0x1000, 16, &.{ 0x1100, 0x1200 }),
        try test_caller(arena, "a", 0x1100, 16, &.{ 0x1200, 0x1300, 0x1400 }),
        try test_caller(arena, "b", 0x1200, 48, &.{0x1100}),
        try test_caller(arena, "c", 0x1300, 16, &.{ 0x1400, 0x1500 }),
        try test_caller(arena, "d", 0x1400, 64, &.{0x1300}),
        try test_caller(arena, "big", 0x1500, 480, &.{}),
    } };
    const chain = try graph.deepest(0x1000);
    try std.testing.expectEqual(@as(u32, 640), chain.depth);
    try expect_chain(&.{ "root", "b", "a", "d", "c", "big" }, chain);
}

test "a call cycle beyond the search budget gets an upper bound" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]u32{ 1 << 20, 1 }, [_]u32{ 512, 992 }) |budget, depth| {
        var graph: Graph = .{ .arena = arena, .budget = budget, .functions = &.{
            try test_caller(arena, "a", 0x1100, 16, &.{ 0x1200, 0x1300 }),
            try test_caller(arena, "b", 0x1200, 496, &.{0x1100}),
            try test_caller(arena, "big", 0x1300, 480, &.{}),
        } };
        try std.testing.expectEqual(depth, (try graph.deepest(0x1100)).depth);
    }
}

test "a call into the middle of a function counts its whole frame" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var graph: Graph = .{ .arena = arena, .functions = &.{
        try test_caller(arena, "root", 0x1000, 16, &.{0x1104}),
        try test_caller(arena, "large", 0x1100, 496, &.{0x1000}),
    } };
    try std.testing.expectEqual(@as(u32, 512), (try graph.deepest(0x1000)).depth);
}

test "a direct call to a label without a size is an error and one into ROM is not" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var graph: Graph = .{ .arena = arena, .functions = &.{try test_caller(arena, "root", 0x1000, 16, &.{0x1100})} };
    try std.testing.expectError(error.UnknownCallTarget, graph.deepest(0x1000));
    const rom_call = [_]u8{
        0x41, 0x11, // c.addi sp, -16
        0xb7, 0x00, 0x00, 0x40, // lui ra, 0x40000
        0xe7, 0x80, 0x80, 0x4a, // jalr ra, 0x4a8(ra)
        0x82, 0x80, // c.jr ra
    };
    graph = .{ .arena = arena, .functions = &.{test_function("root", 0x1000, &rom_call)} };
    try std.testing.expectEqual(@as(u32, 16), (try graph.deepest(0x1000)).depth);
}

test "a constant does not outlive an unconditional jump" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const code = [_]u8{
        0x85, 0x47, // c.li a5, 1
        0x91, 0xc1, // c.beqz a1, 4
        0x82, 0x80, // c.jr ra
        0x82, 0x97, // c.jalr a5
        0x82, 0x80, // c.jr ra
    };
    var graph: Graph = .{ .arena = arena_state.allocator(), .functions = &.{test_function("root", 0x1000, &code)} };
    try std.testing.expectEqual(@as(u32, 0), (try graph.deepest(0x1000)).depth);
}
