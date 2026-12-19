//! Eager S31 task FP frame and shared assembly for both switch paths.
const std = @import("std");

pub const Frame = extern struct {
    pc: u32 = 0,
    sp: u32 = 0,
    fp: u32 = 0,
    float: [32]u32 = @splat(0),
    fcsr: u32 = 0,
    mstatus: u32 = 0x2800,
    mcause: u32 = 0x80000000,
    mtval: u32 = 0,
};
pub const stack_size = std.mem.Alignment.@"16".forward(@sizeOf(Frame));

// A voluntary context's MPP describes the last trap, not its running
// privilege. Synthesize a machine-mode return when dispatch selects it.
// Tasks always return to CLIC thread level, regardless of stale trap MPIL.
// IDF v6.1.1 vectors_const.h:21 and vectors.S:547-550.
const thread_return = "li t0, 0x00ff0000\ncsrc mcause, t0\nli t0, 0x80000000\ncsrs mcause, t0\n";

const cooperative_return = "li a2, 0x1800\ncsrs mstatus, a2\n";

// Only the caller core's current stack is touched before the hart check.
// Both paths restore t0 and sp; mscratch remains unchanged. No primary
// interrupt-stack address may be loaded on the reject path.
pub const entry_guard =
    \\addi sp, sp, -16
    \\sw t0, 0(sp)
    \\csrr t0, mhartid
    \\andi t0, t0, 1
    \\bnez t0, 1f
    \\lw t0, 0(sp)
    \\addi sp, sp, 16
    \\j 2f
    \\1:
    \\lw t0, 0(sp)
    \\addi sp, sp, 16
    \\tail %[wrong_core]
    \\2:
;

fn insert_before(comptime source: []const u8, comptime marker: []const u8, comptime addition: []const u8) []const u8 {
    const offset = std.mem.indexOf(u8, source, marker) orelse @compileError("RTOS integer assembly marker changed");
    return source[0..offset] ++ addition ++ source[offset..];
}

// All task-to-task transfers run with MIE clear. The destination either
// leaves its own critical section or is the interrupted continuation,
// which restores the original trap frame before its final mret.
pub const task_return = thread_return ++
    "li t0, 0x1888\ncsrc mstatus, t0\nli t0, 0x1800\ncsrs mstatus, t0\ncsrw mepc, a2\nmret\n";

pub inline fn enter_thread() void {
    asm volatile ("la a2, 1f\n" ++ task_return ++ "1:\n" ::: .{ .x5 = true, .x12 = true, .memory = true });
}

pub fn cooperative(comptime integer_asm: []const u8) []const u8 {
    @setEvalBranchQuota(10_000);
    const restored = insert_before(integer_asm, "jr a2", restore ++ "\n");
    const jump = std.mem.indexOf(u8, restored, "jr a2").?;
    return save ++ "\n" ++ restored[0..jump] ++ task_return ++ restored[jump + "jr a2".len ..];
}

pub fn forced(comptime integer_asm: []const u8) []const u8 {
    @setEvalBranchQuota(10_000);
    const allocation = "addi sp, sp, -16";
    const offset = std.mem.indexOf(u8, integer_asm, allocation) orelse @compileError("RTOS context allocation changed");
    const expanded = integer_asm[0..offset] ++ "addi sp, sp, -160" ++ integer_asm[offset + allocation.len ..];
    const saved = insert_before(expanded, "jal %[interrupt_handler_c]", save ++ "\n");
    const restored = insert_before(saved, "lw a1, 0(sp)", "mv a1, sp\n" ++ restore ++ "\n");
    const machine_return = insert_before(restored, "csrw mepc, a1", cooperative_return);
    // Cover both the voluntary destination and interrupted continuation.
    // Clear before restoring t0, so the task register bank stays intact.
    const voluntary = insert_before(machine_return, "li a2, 0x80", thread_return);
    return insert_before(voluntary, "lw ra, 0*4(sp)", thread_return);
}

pub const save = blk: {
    var code: []const u8 = std.fmt.comptimePrint("csrr t0, mstatus\nsw t0, {d}(a0)\nli t1, 0x6000\ncsrs mstatus, t1\n", .{@offsetOf(Frame, "mstatus")});
    for (0..32) |i| code = code ++ std.fmt.comptimePrint("fsw f{d}, {d}(a0)\n", .{ i, @offsetOf(Frame, "float") + i * 4 });
    break :blk code ++ std.fmt.comptimePrint("frcsr t1\nsw t1, {d}(a0)\ncsrr t1, mcause\nsw t1, {d}(a0)\ncsrr t1, mtval\nsw t1, {d}(a0)\n", .{ @offsetOf(Frame, "fcsr"), @offsetOf(Frame, "mcause"), @offsetOf(Frame, "mtval") });
};
pub const restore = blk: {
    var code: []const u8 = "li t0, 0x6000\ncsrs mstatus, t0\n";
    for (0..32) |i| code = code ++ std.fmt.comptimePrint("flw f{d}, {d}(a1)\n", .{ i, @offsetOf(Frame, "float") + i * 4 });
    break :blk code ++ std.fmt.comptimePrint("lw t0, {d}(a1)\nfscsr t0\nlw t0, {d}(a1)\ncsrw mcause, t0\nlw t0, {d}(a1)\ncsrw mtval, t0\nlw t0, {d}(a1)\ncsrw mstatus, t0\n", .{ @offsetOf(Frame, "fcsr"), @offsetOf(Frame, "mcause"), @offsetOf(Frame, "mtval"), @offsetOf(Frame, "mstatus") });
};

// Interpret the actual emitted assembly, so the tests exercise offsets,
// instruction ordering and temporary FS enablement without a RISC-V host.
const Machine = struct {
    float: [32]u32,
    fcsr: u32,
    mstatus: u32,
    mcause: u32,
    mtval: u32,
    temp: [4]u32 = @splat(0),
    mepc: u32 = 0,
    privilege: u2 = 3,
    mil: u8 = 0,

    fn temporary(self: *Machine, name: []const u8) *u32 {
        if (std.mem.eql(u8, name, "t0")) return &self.temp[0];
        if (std.mem.eql(u8, name, "t1")) return &self.temp[1];
        if (std.mem.eql(u8, name, "a2")) return &self.temp[2];
        if (std.mem.eql(u8, name, "a1")) return &self.temp[3];
        @panic("unknown temporary");
    }

    fn csr(self: *Machine, name: []const u8) *u32 {
        if (std.mem.eql(u8, name, "mstatus")) return &self.mstatus;
        if (std.mem.eql(u8, name, "mcause")) return &self.mcause;
        if (std.mem.eql(u8, name, "mtval")) return &self.mtval;
        if (std.mem.eql(u8, name, "mepc")) return &self.mepc;
        @panic("unknown CSR");
    }

    fn execute(self: *Machine, source: []const u8, memory: []u32) !void {
        var lines = std.mem.tokenizeScalar(u8, source, '\n');
        while (lines.next()) |line| {
            var tokens = std.mem.tokenizeAny(u8, line, " ,()");
            const op = tokens.next().?;
            if (std.mem.eql(u8, op, "mret")) {
                self.privilege = @truncate(self.mstatus >> 11);
                self.mil = @truncate(self.mcause >> 16);
                const mie = (self.mstatus >> 4) & 8;
                self.mstatus = (self.mstatus & ~@as(u32, 0x1888)) | mie | 0x80;
                continue;
            }
            const reg = tokens.next().?;
            const arg = tokens.next();
            if (std.mem.eql(u8, op, "fsw") or std.mem.eql(u8, op, "flw")) {
                try std.testing.expect(self.mstatus & 0x6000 != 0);
                const index = try std.fmt.parseInt(usize, reg[1..], 10);
                const address = try std.fmt.parseInt(usize, arg.?, 10);
                try std.testing.expect(address % 4 == 0);
                if (std.mem.eql(u8, op, "fsw")) memory[address / 4] = self.float[index] else self.float[index] = memory[address / 4];
                self.mstatus |= 0x6000;
            } else if (std.mem.eql(u8, op, "csrr")) {
                self.temporary(reg).* = self.csr(arg.?).*;
            } else if (std.mem.eql(u8, op, "csrw")) {
                self.csr(reg).* = self.temporary(arg.?).*;
            } else if (std.mem.eql(u8, op, "csrs")) {
                self.csr(reg).* |= self.temporary(arg.?).*;
            } else if (std.mem.eql(u8, op, "csrc")) {
                self.csr(reg).* &= ~self.temporary(arg.?).*;
            } else if (std.mem.eql(u8, op, "li")) {
                self.temporary(reg).* = try std.fmt.parseInt(u32, arg.?, 0);
            } else if (std.mem.eql(u8, op, "sw") or std.mem.eql(u8, op, "lw")) {
                const address = try std.fmt.parseInt(usize, arg.?, 10);
                if (std.mem.eql(u8, op, "sw")) memory[address / 4] = self.temporary(reg).* else self.temporary(reg).* = memory[address / 4];
            } else if (std.mem.eql(u8, op, "frcsr")) {
                try std.testing.expect(self.mstatus & 0x6000 != 0);
                self.temporary(reg).* = self.fcsr;
            } else if (std.mem.eql(u8, op, "fscsr")) {
                try std.testing.expect(self.mstatus & 0x6000 != 0);
                self.fcsr = self.temporary(reg).*;
                self.mstatus |= 0x6000;
            } else return error.UnknownInstruction;
        }
    }
};

test "eager FP assembly isolates task patterns and preserves every FS mode" {
    for (0..4) |fs| {
        var first: Machine = .{ .float = undefined, .fcsr = 0x61, .mstatus = @as(u32, @intCast(fs)) << 13 | 0x1800, .mcause = 0x31230000, .mtval = 0xdeadbeef };
        var second: Machine = .{ .float = undefined, .fcsr = 0xa2, .mstatus = 0x3800, .mcause = 0x45670000, .mtval = 0x12345678 };
        for (0..32) |i| {
            first.float[i] = 0xaaff0000 + @as(u32, @intCast(i));
            second.float[i] = 0x5500ff00 + @as(u32, @intCast(i));
        }
        const original = first;
        const peer = second;
        var first_words: [stack_size / 4 + 1]u32 = @splat(0xa5a5a5a5);
        var second_words = first_words;
        try first.execute(save, &first_words);
        try second.execute(save, &second_words);
        // Resume the peer in the outgoing register bank, then switch back.
        try first.execute(restore, &second_words);
        try std.testing.expectEqualSlices(u32, &peer.float, &first.float);
        try std.testing.expectEqual(peer.fcsr, first.fcsr);
        try std.testing.expectEqual(peer.mstatus, first.mstatus);
        try first.execute(restore, &first_words);
        try std.testing.expectEqualSlices(u32, &original.float, &first.float);
        try std.testing.expectEqual(original.fcsr, first.fcsr);
        try std.testing.expectEqual(original.mstatus, first.mstatus);
        try std.testing.expectEqual(original.mcause, first.mcause);
        try std.testing.expectEqual(original.mtval, first.mtval);
        try std.testing.expectEqualSlices(u32, &.{ 0xa5a5a5a5, 0xa5a5a5a5, 0xa5a5a5a5 }, first_words[0..3]);
        try std.testing.expectEqual(@as(u32, 0xa5a5a5a5), first_words[first_words.len - 1]);
    }
}

test "new FP frame restores zero registers with FS Initial" {
    var frame: Frame = .{};
    var machine: Machine = .{ .float = @splat(0xffffffff), .fcsr = 0xff, .mstatus = 0, .mcause = 0xffffffff, .mtval = 0xffffffff };
    try machine.execute(restore, @as(*[@sizeOf(Frame) / 4]u32, @ptrCast(&frame)));
    try std.testing.expectEqualSlices(u32, &@as([32]u32, @splat(0)), &machine.float);
    try std.testing.expectEqual(@as(u32, 0), machine.fcsr);
    try std.testing.expectEqual(@as(u32, 0x2800), machine.mstatus);
    try std.testing.expectEqual(@as(usize, 0), stack_size % 16);
}

test "forced dispatch resumes voluntary contexts in Machine for every FS and prior MPP" {
    // Include the real injection markers and extract the emitted return tail.
    // Without cooperative_return, saved MPP=User/Supervisor resumes there.
    const integer_template =
        \\addi sp, sp, -16
        \\jal %[interrupt_handler_c]
        \\lw a1, 0(sp)
        \\li a2, 0x80
        \\csrc mstatus, a2
        \\csrw mepc, a1
        \\mret
        \\lw ra, 0*4(sp)
    ;
    const generated = comptime forced(integer_template);
    const tail_start = comptime std.mem.indexOf(u8, generated, thread_return).?;
    const tail_end = comptime std.mem.indexOfPos(u8, generated, tail_start, "mret").? + 4;
    const tail = generated[tail_start..tail_end];
    for (0..4) |fs| {
        for ([_]u2{ 0, 1, 3 }) |prior_mpp| {
            for ([_]u32{ 0, 0x80 }) |mpie| {
                const saved_status = (@as(u32, @intCast(fs)) << 13) | (@as(u32, prior_mpp) << 11) | mpie;
                var machine: Machine = .{
                    .float = @splat(0x3f812345),
                    .fcsr = 0x61,
                    .mstatus = saved_status,
                    .mcause = 0x3000001f,
                    .mtval = 0x98765432,
                };
                machine.temp[3] = 0x40001234;
                const before = machine;
                var untouched_memory: [1]u32 = .{saved_status};
                try machine.execute(tail, &untouched_memory);
                try std.testing.expectEqual(@as(u2, 3), machine.privilege);
                try std.testing.expectEqual(@as(u32, 0), machine.mstatus & 8);
                try std.testing.expectEqual(saved_status & 0x6000, machine.mstatus & 0x6000);
                try std.testing.expectEqual(@as(u32, 0x40001234), machine.mepc);
                try std.testing.expectEqual(@as(u8, 0), machine.mil);
                try std.testing.expectEqual((before.mcause & ~@as(u32, 0xff0000)) | 0x80000000, machine.mcause);
                try std.testing.expectEqual(before.mtval, machine.mtval);
                try std.testing.expectEqual(before.fcsr, machine.fcsr);
                try std.testing.expectEqualSlices(u32, &before.float, &machine.float);
                try std.testing.expectEqual(saved_status, untouched_memory[0]);
            }
        }
    }
}

test "naked dispatch rejects secondary before primary stack access and preserves local registers" {
    for ([_]u32{ 0, 1 }) |hart| {
        for ([_]u32{ 0, 0x2f123400 }) |scratch| {
            const initial_sp: u32 = if (hart == 0) 0x2f100000 else 0x2f200000;
            var sp = initial_sp;
            var t0: u32 = 0xa5a55a5a;
            const mscratch = scratch;
            var local_word: u32 = undefined;
            var touched_primary = false;
            var faulted = false;
            // Interpret the actual prologue, appending an observable primary
            // access sentinel after the guard's successful continuation.
            const code = entry_guard ++ "\nprimary_stack_access\n";
            var lines: [32][]const u8 = undefined;
            var count: usize = 0;
            var iterator = std.mem.tokenizeScalar(u8, code, '\n');
            while (iterator.next()) |line| {
                lines[count] = line;
                count += 1;
            }
            var pc: usize = 0;
            while (pc < count) : (pc += 1) {
                const line = lines[pc];
                if (std.mem.eql(u8, line, "addi sp, sp, -16")) {
                    sp -= 16;
                } else if (std.mem.eql(u8, line, "addi sp, sp, 16")) {
                    sp += 16;
                } else if (std.mem.eql(u8, line, "sw t0, 0(sp)")) {
                    try std.testing.expectEqual(initial_sp - 16, sp);
                    local_word = t0;
                } else if (std.mem.eql(u8, line, "lw t0, 0(sp)")) {
                    try std.testing.expectEqual(initial_sp - 16, sp);
                    t0 = local_word;
                } else if (std.mem.eql(u8, line, "csrr t0, mhartid")) {
                    t0 = hart;
                } else if (std.mem.eql(u8, line, "andi t0, t0, 1")) {
                    t0 &= 1;
                } else if (std.mem.eql(u8, line, "bnez t0, 1f")) {
                    if (t0 != 0) while (!std.mem.eql(u8, lines[pc], "1:")) : (pc += 1) {};
                } else if (std.mem.eql(u8, line, "j 2f")) {
                    while (!std.mem.eql(u8, lines[pc], "2:")) : (pc += 1) {}
                } else if (std.mem.eql(u8, line, "tail %[wrong_core]")) {
                    faulted = true;
                    break;
                } else if (std.mem.eql(u8, line, "primary_stack_access")) {
                    touched_primary = true;
                } else if (!std.mem.endsWith(u8, line, ":")) return error.UnknownInstruction;
            }
            try std.testing.expectEqual(hart == 1, faulted);
            try std.testing.expectEqual(hart == 0, touched_primary);
            try std.testing.expectEqual(initial_sp, sp);
            try std.testing.expectEqual(@as(u32, 0xa5a55a5a), t0);
            try std.testing.expectEqual(scratch, mscratch);
        }
    }
}

test "RTOS assembly entry points place core guard before protected operations" {
    const source = @embedFile("rtos.zig");
    for ([_][]const u8{
        "pub inline fn enter_critical_section()",
        "pub inline fn leave(cs: CriticalSection)",
        "pub fn yield_from_isr()",
        "fn interrupt_handler_c(context:",
        "fn dispatch_from_interrupt(context:",
        "inline fn context_switch(prev_context:",
        "inline fn set_dispatch_pending(pending:",
        "inline fn assert_in_cs()",
    }) |entry| {
        const offset = std.mem.indexOf(u8, source, entry).?;
        const body = source[offset..];
        const open = std.mem.indexOfScalar(u8, body, '{').?;
        const remaining = std.mem.trimStart(u8, body[open + 1 ..], " \n");
        try std.testing.expect(std.mem.startsWith(u8, remaining, "if (comptime s31_fp) require_core0();"));
    }
    const naked = source[std.mem.indexOf(u8, source, "pub fn handler_fn()").?..];
    const guard = std.mem.indexOf(u8, naked, "asm volatile (fp_context.entry_guard").?;
    const frame = std.mem.indexOf(u8, naked, "const integer_asm").?;
    try std.testing.expect(guard < frame);

    const prepare = @embedFile("radio/task_prepare.zig");
    for ([_][]const u8{ ") !*rtos.Task {", "fn call() callconv(.c) void {" }) |entry| {
        const offset = std.mem.indexOf(u8, prepare, entry).?;
        const remaining = std.mem.trimStart(u8, prepare[offset + entry.len ..], " \n");
        try std.testing.expect(std.mem.startsWith(u8, remaining, "if (comptime s31) rtos.require_task_context();"));
    }
}

// Exercise every possible MPIL byte, including hardware's encoded level 1.
// Both dispatch exits use this same emitted sequence before restoring t0.
test "dispatch returns every priority to thread level" {
    for (0..256) |mpil| {
        var machine: Machine = .{ .float = @splat(0), .fcsr = 0, .mstatus = 0x1880, .mcause = 0xb000003f | (@as(u32, @intCast(mpil)) << 16), .mtval = 0, .mil = 0x3f };
        var memory: [1]u32 = .{0};
        try machine.execute(thread_return ++ "mret\n", &memory);
        try std.testing.expectEqual(@as(u8, 0), machine.mil);
        for (1..8) |priority| {
            try std.testing.expect(priority * 32 + 31 > machine.mil);
        }
    }
}

fn check_task_transfer() !void {
    for (0..256) |level| {
        var machine: Machine = .{ .float = @splat(7), .fcsr = 0x61, .mstatus = 0x7880, .mcause = @as(u32, @intCast(level)) << 16, .mtval = 9, .mil = @intCast(level) };
        machine.temp[2] = 0x40001234;
        var memory = [_]u32{0};
        try machine.execute(task_return, &memory);
        try std.testing.expectEqual(@as(u8, 0), machine.mil);
        try std.testing.expectEqual(@as(u2, 3), machine.privilege);
        try std.testing.expectEqual(@as(u32, 0), machine.mstatus & 8);
        try std.testing.expectEqual(@as(u32, 0x6000), machine.mstatus & 0x6000);
        try std.testing.expectEqual(@as(u32, 0x40001234), machine.mepc);
    }
}

test "initial scheduler task enters thread level before enabling interrupts" {
    try check_task_transfer();
    const source = @embedFile("rtos.zig");
    const init_source = source[std.mem.indexOf(u8, source, "pub fn init()").?..];
    try std.testing.expect(std.mem.indexOf(u8, init_source, "require_task_context();").? < std.mem.indexOf(u8, init_source, "enter_critical_section();").?);
    try std.testing.expect(std.mem.indexOf(u8, init_source, "fp_context.enter_thread();").? < std.mem.indexOf(u8, init_source, "init_scheduler(&main_task);").?);
}

test "cooperative new task and yield sleep join resumes use thread return" {
    const assembly = comptime cooperative("jr a2\n");
    try std.testing.expect(std.mem.indexOf(u8, assembly, "jr a2") == null);
    try std.testing.expect(std.mem.indexOf(u8, assembly, restore).? < std.mem.indexOf(u8, assembly, task_return).?);
    try check_task_transfer();
}

test "cooperative resume of preempted task reaches thread continuation" {
    try check_task_transfer();
    // The continuation's final mret is covered for every MPIL value by
    // dispatch returns every priority to thread level.
    const assembly = comptime forced("addi sp, sp, -16\njal %[interrupt_handler_c]\nlw a1, 0(sp)\nli a2, 0x80\ncsrw mepc, a1\nmret\nlw ra, 0*4(sp)\n");
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, assembly, thread_return));
}

// This checks emitted return fields, not the unverified silicon condition.
test "new and resumed task returns select identical CLIC return fields" {
    var frame: Frame = .{};
    var fresh: Machine = .{ .float = @splat(0), .fcsr = 0, .mstatus = 0, .mcause = 0, .mtval = 0, .mil = 0x3f };
    const words = @as(*[@sizeOf(Frame) / 4]u32, @ptrCast(&frame));
    try fresh.execute(restore, words);
    var resumed = fresh;
    resumed.mcause = 0x883f002f;
    var empty = [_]u32{0};
    try fresh.execute(task_return, &empty);
    try resumed.execute(task_return, &empty);
    // MPP/MPIE are aliases of mstatus on hardware; this interpreter keeps
    // raw CSR storage separate. Compare the cause-only fields here and
    // their status aliases separately.
    const return_fields: u32 = 0xc0ff0000;
    try std.testing.expectEqual(@as(u32, 0x80000000), fresh.mcause & return_fields);
    try std.testing.expectEqual(fresh.mcause & return_fields, resumed.mcause & return_fields);
    try std.testing.expectEqual(fresh.mstatus & 0x1888, resumed.mstatus & 0x1888);
    try std.testing.expectEqual(@as(u8, 0), fresh.mil);
    try std.testing.expectEqual(fresh.mil, resumed.mil);
    const scheduler = @embedFile("rtos.zig");
    try std.testing.expect(std.mem.indexOf(u8, scheduler, "mcause: u32 = 0x80000000,") != null);
}
