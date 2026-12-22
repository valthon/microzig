const std = @import("std");
const mz = @import("microzig");
const hal = mz.hal;
const mmu = hal.mmu;
const sv32 = mmu.sv32;
const irq = mz.cpu.interrupt;
const csr = mz.cpu.csr;
const usb = hal.usb_serial_jtag;
const multicore = hal.system.multicore;
const code = @import("s31_user/check_code.zig");
const timer = @import("s31_user/timer.zig");
const kernel_check = @import("s31_user/kernel_check.zig");

pub const panic = mz.panic;
pub const std_options = mz.std_options(.{ .logFn = usb.logger.log });
pub const microzig_options: mz.Options = .{
    .hal = .{ .multicore = .{ .enable = true, .on_doorbell = doorbell_handler }, .usb_serial_jtag_log_interrupt = null },
    .interrupts = .{ .interrupt8 = .{ .c = timer_handler } },
};
comptime {
    mz.export_startup();
}

const code_va = 0x1000_0000;
const data_va = 0x1001_0000;
const shared_va = 0x1002_0000;
const page = sv32.page_size;
const Atomic = std.atomic.Value(u32);
var tables: [2][4]sv32.Table = undefined;
var data: [2][page]u8 align(page) = undefined;
var barrier: [page]u8 align(page) = undefined;
var spaces: [2]mmu.AddressSpace = undefined;
var secondary_stack: [8192]u8 align(16) = undefined;
var secondary_interrupt_stack: [4096]u8 align(16) = undefined;

fn say(comptime format: []const u8, args: anytype) void {
    var buffer: [192]u8 = undefined;
    const line = std.mem.print(&buffer, format ++ "\r\n", args) catch unreachable;
    usb.logger.write_diagnostic(line, .from_ms(300)) catch {};
}

const TrapInfo = extern struct {
    tag: u32 = 0,
    access: u32 = 0,
    address: u32 = 0,

    fn encode(trap: mmu.Trap) TrapInfo {
        var info: TrapInfo = .{ .tag = @backingInt(std.meta.activeTag(trap)) };
        switch (trap) {
            .misaligned, .access_fault, .page_fault => |fault| {
                info.access = @backingInt(fault.access);
                info.address = fault.address;
            },
            .other => |cause| info.address = cause,
            else => {},
        }
        return info;
    }

    fn name(self: TrapInfo) []const u8 {
        return @tagName(@as(std.meta.Tag(mmu.Trap), @fromBackingInt(@intCast(self.tag))));
    }
};

const Detail = extern struct {
    kind: enum(u32) { none, trap, value } = .none,
    pc: u32 = 0,
    cause: u32 = 0,
    value: u32 = 0,
    expected_trap: TrapInfo = .{},
    actual_trap: TrapInfo = .{},
    expected_value: u32 = 0,
    actual_value: u32 = 0,
};

// Each hart writes its own slot. The secondary publishes its finished result
// to the primary before releasing the response sequence.
var details: [2]Detail = @splat(.{});

const Result = extern struct {
    state: enum(u32) { pending, pass, fail },
    expected: u32 = 0,
    actual: u32 = 0,
    detail: Detail = .{},
    ecall_cycles: u32 = 0,
    cpu_hz: u32 = 0,

    fn check(expected: u32, actual: u32) Result {
        return .{ .state = if (expected == actual) .pass else .fail, .expected = expected, .actual = actual };
    }
};

fn failed(err: anyerror) Result {
    return .{ .state = .fail, .actual = @intFromError(err), .detail = details[hal.system.core_id()] };
}

const CheckError = anyerror;
const Check = struct { name: []const u8, run: *const fn () CheckError!Result };
const checks = [_]Check{
    .{ .name = "flash_access", .run = flash_access },
    .{ .name = "trap_causes", .run = trap_causes },
    .{ .name = "permissions", .run = permissions },
    .{ .name = "walker", .run = walker },
    .{ .name = "accessed_dirty", .run = accessed_dirty },
    .{ .name = "cross_page_fault", .run = cross_page },
    .{ .name = "copies", .run = copies },
    .{ .name = "interrupts_masked", .run = masked },
    .{ .name = "interrupt_loop", .run = interrupt_check(.spin) },
    .{ .name = "interrupt_user_mask", .run = interrupt_check(.mask_spin) },
    .{ .name = "interrupt_wfi", .run = interrupt_check(.wait) },
    .{ .name = "satp_readback", .run = satp_readback },
    .{ .name = "core1_launch", .run = launch },
    .{ .name = "remap_core0", .run = on_core(remap, 0) },
    .{ .name = "remap_core1", .run = on_core(remap, 1) },
    .{ .name = "remote_remap", .run = remote_remap },
    .{ .name = "doorbell_core1", .run = doorbell_check },
    .{ .name = "parallel_shared_root", .run = same_root },
    .{ .name = "parallel_separate_roots", .run = separate_roots },
    .{ .name = "reservation_core0", .run = on_core(reservation, 0) },
    .{ .name = "reservation_core1", .run = on_core(reservation, 1) },
    .{ .name = "extension_gates_core0", .run = on_core(extension_gates, 0) },
    .{ .name = "extension_gates_core1", .run = on_core(extension_gates, 1) },
    .{ .name = "user_csrs_core0", .run = on_core(user_csrs, 0) },
    .{ .name = "user_csrs_core1", .run = on_core(user_csrs, 1) },
    .{ .name = "registers_core0", .run = on_core(registers, 0) },
    .{ .name = "registers_core1", .run = on_core(registers, 1) },
    .{ .name = "psram_tables", .run = psram_check(true) },
    .{ .name = "psram_data", .run = psram_check(false) },
    .{ .name = "tlb_refill_cycles", .run = tlb_refill_cycles },
    .{ .name = "timing", .run = timing },
};

const Log = extern struct { magic: u32, next: u32, armed: u32, results: [checks.len]Result };
// The S31 watchdog-resume probe retains its log here across an HP system reset.
const journal: *volatile Log = @ptrFromInt(0x2e00_0400);
const magic = 0x5333_4d02;

fn watchdog(enable: bool) void {
    const wdt = mz.chip.peripherals.LP_WDT;
    // ESP-IDF v6.1.1 lp_wdt_reg.h; the S31 watchdog-resume probe resets HP
    // with stage 0 set to system reset and preserves the LP journal.
    wdt.WPROTECT.write_raw(0x50d8_3aa1);
    wdt.CONFIG0.write_raw(0);
    if (enable) {
        wdt.CONFIG1.write_raw(200_000);
        wdt.FEED.write_raw(1 << 31);
        wdt.CONFIG0.write_raw((1 << 31) | (3 << 28) | (7 << 16) | (7 << 13) | (1 << 8));
    }
    wdt.WPROTECT.write_raw(0);
}

fn prepare(root: usize, frame: usize) !void {
    spaces[root] = try .init(&tables[root]);
    try spaces[root].map(code_va, @intFromPtr(&code.ram), 2 * page, .read_execute);
    try spaces[root].map(data_va, @intFromPtr(&data[frame]), page, .read_write);
}

fn context(op: code.Op, a0: u32, a1: u32) mmu.Context {
    var ctx: mmu.Context = .init(code.entry(code_va, op), 0);
    ctx.x[10] = a0;
    ctx.x[11] = a1;
    return ctx;
}

fn expect_trap(space: *const mmu.AddressSpace, ctx: *mmu.Context, expected: mmu.Trap) !void {
    const actual = try mmu.run(space, ctx);
    if (!std.meta.eql(expected, actual)) {
        details[hal.system.core_id()] = .{
            .kind = .trap,
            .pc = ctx.pc,
            .cause = ctx.cause,
            .value = ctx.value,
            .expected_trap = .encode(expected),
            .actual_trap = .encode(actual),
        };
        return error.UnexpectedTrap;
    }
}

fn access(space: *const mmu.AddressSpace, op: code.Op, operand: u32, expected: mmu.Trap) !u32 {
    var ctx = context(op, operand, 0x3344_7788);
    try expect_trap(space, &ctx, expected);
    return ctx.x[10];
}

fn page_fault(kind: sv32.Access, address: u32) mmu.Trap {
    return .{ .page_fault = .{ .access = kind, .address = address } };
}

fn flash_access() !Result {
    try prepare(0, 0);
    const space = &spaces[0];
    const flash_pa = @intFromPtr(&code.flash);
    try space.map(shared_va, flash_pa, page, .read_execute);
    var ctx: mmu.Context = .init(shared_va, 0);
    {
        // The reset value, one enable bit per bus master (CPU_APM_FUNC_CTRL_REG in ESP-IDF v6.1.1
        // cpu_apm_reg.h), even if the bootloader left the filter open.
        mz.chip.peripherals.CPU_APM.FUNC_CTRL.write_raw(0xf);
        defer mmu.init();
        try expect_trap(space, &ctx, .{ .access_fault = .{ .access = .fetch, .address = shared_va } });
        _ = try access(space, .load, shared_va, .{ .access_fault = .{ .access = .load, .address = shared_va } });
    }
    try expect_value(space, shared_va, @as(*const u32, @ptrFromInt(flash_pa)).*);
    try expect_trap(space, &ctx, .ecall);
    return .check(73, ctx.x[10]);
}

fn trap_causes() !Result {
    try prepare(0, 0);
    const space = &spaces[0];
    _ = try access(space, .ecall, 0, .ecall);
    _ = try access(space, .breakpoint, 0, .breakpoint);
    _ = try access(space, .illegal, 0, .illegal_instruction);
    _ = try access(space, .csr_cycle, 0, .illegal_instruction);
    _ = try access(space, .csr_time, 0, .illegal_instruction);
    _ = try access(space, .csr_instret, 0, .illegal_instruction);
    _ = try access(space, .amo, data_va + 2, .{ .misaligned = .{ .access = .store, .address = data_va + 2 } });
    try space.map(shared_va, 0x1000_0000, page, .read_write);
    _ = try access(space, .load, shared_va, .{ .access_fault = .{ .access = .load, .address = shared_va } });
    _ = try access(space, .store, shared_va, .{ .access_fault = .{ .access = .store, .address = shared_va } });
    return .check(0, csr.Csr(0x302, u32).read_raw() | csr.Csr(0x303, u32).read_raw());
}

fn permissions() !Result {
    try prepare(0, 0);
    const space = &spaces[0];
    _ = try access(space, .store, data_va, .ecall);
    _ = try access(space, .load, data_va, .ecall);
    try space.protect(data_va, page, .read);
    _ = try access(space, .store, data_va, page_fault(.store, data_va));
    var ctx: mmu.Context = .init(data_va, 0);
    try expect_trap(space, &ctx, page_fault(.fetch, data_va));
    try space.protect(data_va, page, .execute);
    _ = try access(space, .load, data_va, page_fault(.load, data_va));
    try space.unmap(data_va, page);
    _ = try access(space, .load, data_va, page_fault(.load, data_va));
    _ = try access(space, .store, data_va, page_fault(.store, data_va));
    try expect_trap(space, &ctx, page_fault(.fetch, data_va));
    return .check(0, csr.satp.read_raw());
}

fn data_pte() *sv32.Entry {
    const root = tables[0][0].entries[data_va / sv32.megapage_size];
    const leaf: *sv32.Table = @ptrFromInt(@as(u32, root.ppn) * page);
    return &leaf.entries[data_va / page % 1024];
}

fn accessed_dirty() !Result {
    try prepare(0, 0);
    const space = &spaces[0];
    const pte = data_pte();
    pte.accessed = false;
    _ = try access(space, .load, data_va, page_fault(.load, data_va));
    if (pte.accessed) return .check(0, 1);
    pte.accessed = true;
    pte.dirty = false;
    _ = try access(space, .store, data_va, page_fault(.store, data_va));
    return .check(0, @intFromBool(pte.dirty));
}

fn walker() !Result {
    try prepare(0, 0);
    const space = &spaces[0];
    const pte = data_pte();
    const saved = pte.*;
    pte.user = false;
    _ = try access(space, .load, data_va, page_fault(.load, data_va));
    pte.* = saved;
    pte.read = false;
    _ = try access(space, .store, data_va, page_fault(.store, data_va));
    pte.* = .{ .valid = true, .ppn = saved.ppn };
    _ = try access(space, .load, data_va, page_fault(.load, data_va));
    pte.* = saved;
    pte.software = 3;
    _ = try access(space, .load, data_va, .ecall);
    // The S31 walker probe found that it discards PPN bits above PA bit 31.
    pte.ppn |= 1 << 20;
    _ = try access(space, .load, data_va, .ecall);
    pte.* = saved;
    const root = &tables[0][0].entries[data_va / sv32.megapage_size];
    const saved_root = root.*;
    // The S31 walker probe accepts these bits on non-leaf entries.
    root.user = true;
    root.accessed = true;
    root.dirty = true;
    root.global = true;
    _ = try access(space, .load, data_va, .ecall);
    root.* = saved_root;
    _ = try access(space, .load, 0xc000_0010, page_fault(.load, 0xc000_0010));

    const base: u32 = @intFromPtr(&data[0]) & ~@as(u32, sv32.megapage_size - 1);
    const virtual = 0x1080_0000;
    try space.map(virtual, base, sv32.megapage_size, .read);
    const addr = virtual + (@intFromPtr(&data[0]) - base);
    word(0).* = 37;
    try expect_value(space, addr, word(0).*);
    tables[0][0].entries[virtual / sv32.megapage_size].ppn += 1;
    _ = try access(space, .load, addr, page_fault(.load, addr));
    return .check(1, 1);
}

fn cross_page() !Result {
    try prepare(0, 0);
    const at = data_va + page - 2;
    const space = &spaces[0];
    _ = try access(space, .load, at, page_fault(.load, at + 2));
    _ = try access(space, .store, at, page_fault(.store, at + 2));
    try space.map(at + 2, @intFromPtr(&data[1]), page, .read_write);
    _ = try access(space, .store, at, .ecall);
    return .check(0x3344_7788, try access(space, .load, at, .ecall));
}

fn copies() !Result {
    try prepare(0, 0);
    const space = &spaces[0];
    const at = data_va + page - 4;
    const sent = [2]u32{ 0x1357_9bdf, 0x0246_8ace };
    var received: [2]u32 = @splat(0);
    if (space.copy_to_user(at, std.mem.asBytes(&sent))) |_| return .check(1, 0) else |_| {}
    try space.map(data_va + page, @intFromPtr(&data[1]), page, .read_write);
    try space.copy_to_user(at, std.mem.asBytes(&sent));
    try expect_value(space, at, sent[0]);
    try expect_value(space, at + 4, sent[1]);
    try space.copy_from_user(std.mem.asBytes(&received), at);
    return if (received[0] != sent[0]) .check(sent[0], received[0]) else .check(sent[1], received[1]);
}

fn masked() !Result {
    try prepare(0, 0);
    var ctx = context(.ecall, 0, 0);
    {
        const cs = mz.interrupt.enter_critical_section();
        defer cs.leave();
        if (mmu.run(&spaces[0], &ctx)) |_| return .check(1, 0) else |_| {}
    }
    irq.set_priority_threshold(.highest);
    defer irq.set_priority_threshold(.zero);
    if (mmu.run(&spaces[0], &ctx)) |_| return .check(1, 0) else |_| {}
    return .check(1, 1);
}

var isr_rejected: Atomic = .init(0);
var handler_tick: ?u52 = null;
const timing_samples = 31;
fn timer_handler(frame: *mz.cpu.TrapFrame) callconv(.c) void {
    // Latch the same hardware counter used to program the alarm, before
    // acknowledging it. Both paths include the counter snapshot overhead.
    handler_tick = hal.systimer.unit(0).try_read() catch null;
    timer.handler(frame);
    var ctx = context(.ecall, 0, 0);
    const rejected = if (mmu.run(&spaces[0], &ctx)) |_| false else |_| true;
    isr_rejected.store(@intFromBool(rejected), .release);
}

fn interrupt_check(comptime op: code.Op) fn () CheckError!Result {
    return struct {
        fn run() CheckError!Result {
            try prepare(0, 0);
            isr_rejected.store(0, .monotonic);
            timer.arm(2_000);
            defer timer.stop();
            var ctx = context(op, 0, 0);
            // An expiry can arrive before the program has started to wait; the next one then ends it.
            while (ctx.x[10] == 0) try expect_trap(&spaces[0], &ctx, .interrupt);
            return .check(1, @intFromBool(timer.caused_trap(ctx.cause) and timer.expiries.load(.acquire) != 0) & isr_rejected.load(.acquire));
        }
    }.run;
}

fn satp_readback() !Result {
    try prepare(0, 0);
    var value = spaces[0].satp();
    value.asid = 0x155;
    const expected: u32 = @bitCast(value);
    const section = mz.interrupt.enter_critical_section();
    defer section.leave();
    csr.satp.write_raw(expected);
    const actual = csr.satp.read_raw();
    csr.satp.write_raw(0);
    return .check(expected, actual);
}

var request: Atomic = .init(0);
var response: Atomic = .init(0);
var secondary_run: *const fn () CheckError!Result = undefined;
var secondary_result: Result = undefined;
var launched = false;

fn secondary(_: ?*anyopaque) linksection(".ram_text") noreturn {
    irq.enable_interrupts();
    var last: u32 = 0;
    while (true) {
        const command = request.load(.acquire);
        if (last == command) continue;
        details[1] = .{};
        secondary_result = secondary_run() catch |err| failed(err);
        last = command;
        response.store(command, .release);
    }
}

fn launch() !Result {
    try ensure_secondary();
    return .check(1, @intFromBool(launched));
}

fn ensure_secondary() !void {
    if (launched) return;
    try multicore.launch_core1(.{
        .entry = secondary,
        .argument = null,
        .stack = &secondary_stack,
        .interrupt_stack = &secondary_interrupt_stack,
        .timeout_us = 1_000_000,
    });
    launched = true;
}

fn submit(task: *const fn () CheckError!Result) !u32 {
    try ensure_secondary();
    const next = request.load(.monotonic) +% 1;
    secondary_run = task;
    request.store(next, .release);
    return next;
}

fn await_secondary(next: u32) Result {
    // The LP watchdog advances the journal if either hart gets stuck.
    while (response.load(.acquire) != next) {}
    return secondary_result;
}

fn on_core(comptime task: *const fn () CheckError!Result, comptime core: u1) fn () CheckError!Result {
    return struct {
        fn run() CheckError!Result {
            if (core == 0) return task();
            return await_secondary(try submit(task));
        }
    }.run;
}

fn word(index: usize) *u32 {
    return @ptrCast(@alignCast(&data[index]));
}

fn expect_value(space: *const mmu.AddressSpace, address: u32, expected: u32) !void {
    var ctx = context(.load, address, 0);
    try expect_trap(space, &ctx, .ecall);
    const actual = ctx.x[10];
    if (expected != actual) {
        details[hal.system.core_id()] = .{
            .kind = .value,
            .pc = ctx.pc,
            .cause = ctx.cause,
            .value = ctx.value,
            .expected_value = expected,
            .actual_value = actual,
        };
        return error.UnexpectedValue;
    }
}

fn remap() CheckError!Result {
    try prepare(0, 0);
    word(0).* = 17;
    word(1).* = 23;
    const space = &spaces[0];
    try expect_value(space, data_va, 17);
    try space.unmap(data_va, page);
    try space.map(data_va, @intFromPtr(&data[1]), page, .read_write);
    try expect_value(space, data_va, 23);
    try space.protect(data_va, page, .read);
    _ = try access(space, .store, data_va, page_fault(.store, data_va));
    return .check(23, word(1).*);
}

fn remote_value() CheckError!Result {
    return .check(word(1).*, try access(&spaces[0], .load, data_va, .ecall));
}

fn remote_remap() !Result {
    try prepare(0, 0);
    word(0).* = 17;
    word(1).* = 17;
    const before = await_secondary(try submit(remote_value));
    if (before.state != .pass) return before;
    try expect_value(&spaces[0], data_va, 17);
    word(1).* = 23;
    try spaces[0].unmap(data_va, page);
    try spaces[0].map(data_va, @intFromPtr(&data[1]), page, .read_write);
    try expect_value(&spaces[0], data_va, 23);
    return await_secondary(try submit(remote_value));
}

var doorbell_bits: Atomic = .init(0);
fn doorbell_handler(bits: u32) void {
    doorbell_bits.store(bits, .release);
}

fn user_wait_for_doorbell() CheckError!Result {
    var ctx = context(.doorbell, shared_va, 0);
    try expect_trap(&spaces[0], &ctx, .interrupt);
    return .check(1, doorbell_bits.load(.acquire));
}

fn doorbell_check() !Result {
    try prepare(0, 0);
    doorbell_bits.store(0, .monotonic);
    @memset(&barrier, 0);
    try spaces[0].map(shared_va, @intFromPtr(&barrier), page, .read_write);
    const ready: *u32 = @ptrCast(@alignCast(&barrier));
    const next = try submit(user_wait_for_doorbell);
    while (@atomicLoad(u32, ready, .acquire) == 0) {
        if (response.load(.acquire) == next) return await_secondary(next);
    }
    multicore.notify_peer(1) catch |err| {
        _ = await_secondary(next);
        return err;
    };
    return await_secondary(next);
}

fn same_root() !Result {
    return parallel(false);
}

fn separate_roots() !Result {
    return parallel(true);
}

var first_parallel_failure: Atomic = .init(0);

fn parallel(distinct: bool) !Result {
    try prepare(0, 0);
    try prepare(1, 1);
    word(0).* = 17;
    word(1).* = 23;
    @memset(&barrier, 0);
    for (&spaces) |*space| try space.map(shared_va, @intFromPtr(&barrier), page, .read_write);
    first_parallel_failure.store(0, .monotonic);
    const next = try submit(if (distinct) parallel_task(1) else parallel_task(0));
    const local = parallel_task(0)() catch |err| failed(err);
    const remote = await_secondary(next);
    switch (first_parallel_failure.load(.acquire)) {
        1 => return local,
        2 => return remote,
        else => {},
    }
    return if (local.state != .pass) local else remote;
}

fn parallel_task(comptime root: usize) fn () CheckError!Result {
    return struct {
        fn run() CheckError!Result {
            var ctx = context(.parallel, shared_va, data_va);
            ctx.x[12] = 100_000;
            ctx.x[13] = code.barrier_timeout;
            const hart = @as(u32, hal.system.core_id()) + 1;
            expect_trap(&spaces[root], &ctx, .ecall) catch |err| {
                record_parallel_failure(hart);
                return err;
            };
            const result: Result = .check(if (root == 0) 17 else 23, ctx.x[10]);
            if (result.state == .fail and ctx.x[10] != code.barrier_timeout) record_parallel_failure(hart);
            return result;
        }
    }.run;
}

fn record_parallel_failure(hart: u32) void {
    _ = first_parallel_failure.cmpxchgStrong(0, hart, .monotonic, .monotonic);
}

fn reservation() CheckError!Result {
    try prepare(0, 0);
    word(0).* = 71;
    try expect_value(&spaces[0], data_va, 71);
    _ = try access(&spaces[0], .lr, data_va, .ecall);
    const stored = try access(&spaces[0], .sc, data_va, .ecall);
    if (stored == 0) return .check(1, 0);
    return .check(71, word(0).*);
}

fn extension_gates() CheckError!Result {
    try prepare(0, 0);
    const hwlp = csr.Csr(0x7f1, u32);
    const pie = csr.Csr(0x7f2, u32);
    const saved_hwlp = hwlp.read_raw();
    const saved_pie = pie.read_raw();
    defer {
        hwlp.write_raw(saved_hwlp);
        pie.write_raw(saved_pie);
    }
    hwlp.write_raw(1);
    pie.write_raw(1);
    const enabled_hwlp = hwlp.read_raw();
    const enabled_pie = pie.read_raw();
    _ = try access(&spaces[0], .hwlp, 0, .illegal_instruction);
    _ = try access(&spaces[0], .pie, 0, .illegal_instruction);
    if (hwlp.read_raw() != enabled_hwlp) return .check(enabled_hwlp, hwlp.read_raw());
    return .check(enabled_pie, pie.read_raw());
}

fn user_csrs() CheckError!Result {
    try prepare(0, 0);
    const space = &spaces[0];
    const jvt = csr.Csr(0x017, u32);
    const previous = jvt.read_raw();
    defer jvt.write_raw(previous);
    jvt.write_raw(0x0790_0000);
    const firmware_jvt = jvt.read_raw();
    if (firmware_jvt == 0) return error.JumpTableBaseNotWritable;
    var fresh = context(.csr_read, 0, 0);
    try expect_trap(space, &fresh, .ecall);
    var write = context(.csr_write, 0x0780_003f, 0x21);
    try expect_trap(space, &write, .ecall);
    var other = context(.csr_read, 0, 0);
    try expect_trap(space, &other, .ecall);
    for ([_]usize{ 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25 }) |i| {
        if (fresh.x[i] != other.x[i]) return .check(fresh.x[i], other.x[i]);
    }
    if (fresh.x[13] != 0) return .check(0, fresh.x[13]);
    // The program gets back the jump table base and floating-point control that
    // it read itself. fcsr does not hold these two bits of CSR 0x800.
    const own_jvt = 0x0780_0000;
    const own_fxcr = write.x[8];
    if (write.x[13] != own_jvt) return .check(own_jvt, write.x[13]);
    if (own_fxcr & 0x0080_0020 != 0x0080_0020) return .check(0x0080_0020, own_fxcr);
    if (write.jvt != own_jvt) return .check(own_jvt, write.jvt);
    if (write.fxcr != own_fxcr) return .check(own_fxcr, write.fxcr);
    write.pc = code.entry(code_va, .csr_read);
    try expect_trap(space, &write, .ecall);
    if (write.x[13] != own_jvt) return .check(own_jvt, write.x[13]);
    if (write.x[8] != own_fxcr) return .check(own_fxcr, write.x[8]);
    if (jvt.read_raw() != firmware_jvt) return .check(firmware_jvt, jvt.read_raw());
    return .check(0x21, write.x[9]);
}

fn registers() CheckError!Result {
    try prepare(0, 0);
    const space = &spaces[0];
    const fp = csr.Csr(0x800, u32);
    const previous = fp.read_raw();
    defer fp.write_raw(previous);
    csr.Csr(3, u32).write_raw(0x21);
    const expected = fp.read_raw();
    var ctx = context(.float_write, 0, 0);
    try expect_trap(space, &ctx, .ecall);
    ctx.pc = code.entry(code_va, .overwrite);
    const vectors = csr.mtvec.read_raw();
    const table = csr.Csr(0x307, u32).read_raw();
    const kernel = kernel_check.check(space, &ctx);
    if (kernel != 0) return .check(0, kernel);
    if (csr.mtvec.read_raw() != vectors) return .check(vectors, csr.mtvec.read_raw());
    if (csr.Csr(0x307, u32).read_raw() != table) return .check(table, csr.Csr(0x307, u32).read_raw());
    if (ctx.f[0] != 31) return .check(31, ctx.f[0]);
    for (1..32) |i| {
        if (ctx.x[i] != i) return .check(@intCast(i), ctx.x[i]);
        if (ctx.f[i] != i) return .check(@intCast(i), ctx.f[i]);
    }
    var fresh = context(.ecall, 0, 0);
    try expect_trap(space, &fresh, .ecall);
    for (fresh.x, fresh.f) |x, f| {
        if (x | f != 0) return .check(0, x | f);
    }
    return .check(expected, fp.read_raw());
}

var psram_memory: ?[]u8 = null;
var psram_error: ?anyerror = null;

fn psram_check(comptime use_psram_tables: bool) fn () CheckError!Result {
    return struct {
        fn run() CheckError!Result {
            if (psram_memory == null and psram_error == null) {
                psram_memory = hal.system.psram.init() catch |err| failed: {
                    psram_error = err;
                    break :failed null;
                };
            }
            const memory = psram_memory orelse return psram_error.?;
            const pool: *[2]sv32.Table = @ptrCast(@alignCast(memory.ptr));
            var space = try mmu.AddressSpace.init(if (use_psram_tables) pool else &tables[0]);
            const backing: *u32 = if (use_psram_tables) word(0) else @ptrCast(@alignCast(memory.ptr + 2 * page));
            backing.* = 17;
            try space.map(code_va, @intFromPtr(&code.ram), 2 * page, .read_execute);
            try space.map(data_va, @intFromPtr(backing), page, .read_write);
            try expect_value(&space, data_va, 17);
            _ = try access(&space, .amo, data_va, .ecall);
            if (backing.* != 0x3344_7799) return .check(0x3344_7799, backing.*);
            _ = try access(&space, .lrsc, data_va, .ecall);
            if (backing.* != 0x3344_779a) return .check(0x3344_779a, backing.*);
            if (!use_psram_tables) {
                try space.protect(data_va, page, .execute);
                var ctx: mmu.Context = .init(data_va, 0);
                try expect_trap(&space, &ctx, .{ .access_fault = .{ .access = .fetch, .address = data_va } });
            }
            return .check(0, csr.satp.read_raw());
        }
    }.run;
}

fn tlb_refill_cycles() !Result {
    try prepare(0, 0);
    const samples = 16;
    for (1..samples) |i| try spaces[0].map(data_va + i * page, @intFromPtr(&data[0]), page, .read);
    var hot = context(.refill, data_va, 0);
    hot.x[12] = samples;
    var cold = context(.refill, data_va, page);
    cold.x[12] = samples;
    return .{ .state = .pass, .expected = try fewest_cycles(hot), .actual = try fewest_cycles(cold) };
}

/// Fewest cycles over several runs of the same program: the first ones also fill the flash cache.
fn fewest_cycles(program: mmu.Context) !u32 {
    var best: u32 = std.math.maxInt(u32);
    for (0..16) |_| {
        var ctx = program;
        const start = csr.cycle.read_raw();
        const trap = try mmu.run(&spaces[0], &ctx);
        best = @min(best, csr.cycle.read_raw() -% start);
        if (trap != .ecall) return error.UnexpectedTrap;
    }
    return best;
}

fn timing() !Result {
    try prepare(0, 0);
    const round_trip = try fewest_cycles(context(.ecall, 0, 0));

    var direct: [timing_samples]u32 = undefined;
    var user: [timing_samples]u32 = undefined;
    for (&direct, &user) |*direct_sample, *user_sample| {
        direct_sample.* = try interrupt_sample(false);
        user_sample.* = try interrupt_sample(true);
    }
    std.mem.sort(u32, &direct, {}, std.sort.asc(u32));
    std.mem.sort(u32, &user, {}, std.sort.asc(u32));
    return .{
        .state = .pass,
        .expected = direct[timing_samples / 2],
        .actual = user[timing_samples / 2],
        .ecall_cycles = round_trip,
        .cpu_hz = (try hal.clocks.read_frequencies()).cpu,
    };
}

fn interrupt_sample(in_user: bool) !u32 {
    for (0..8) |_| {
        if (try try_interrupt_sample(in_user)) |sample| return sample;
    }
    return error.NoValidTimerSample;
}

fn try_interrupt_sample(in_user: bool) !?u32 {
    const period_us = 1_000;
    const target = start: {
        const cs = mz.interrupt.enter_critical_section();
        defer cs.leave();
        timer.arm(period_us);
        break :start timer.next_target();
    };
    const compare = sample: {
        defer timer.stop();
        const compare = target orelse return null;
        if (in_user) {
            var ctx = context(.spin, 0, 0);
            try expect_trap(&spaces[0], &ctx, .interrupt);
            // This guest sets a0 on its first instruction. An interrupt taken
            // before that instruction does not measure delivery from user code.
            if (ctx.x[10] == 0 or !timer.caused_trap(ctx.cause)) return null;
        } else {
            while (timer.expiries.load(.acquire) == 0) {}
        }
        break :sample compare;
    };
    // A pre-entry expiry can be handled in M-mode and the following one can
    // stop the guest. Discard that sample rather than time the second expiry
    // against the first target. Also reject an ambiguous or stale readback.
    if (timer.expiries.load(.acquire) != 1) return null;
    const tick = handler_tick orelse return error.TimerSnapshotTimeout;
    if (tick < compare or tick - compare >= period_us * hal.systimer.ticks_per_us()) return null;
    return @intCast(tick - compare);
}

fn report(index: usize, result: Result) void {
    const name = checks[index].name;
    switch (result.state) {
        .pass => {
            say("SELFTEST s31_mmu {s} PASS", .{name});
            if (checks[index].run == timing) {
                const added_ticks = @as(i64, result.actual) - @as(i64, result.expected);
                const ticks_hz = @as(i64, hal.systimer.ticks_per_us()) * 1_000_000;
                const added_cycles = @divTrunc(added_ticks * result.cpu_hz, ticks_hz);
                say("SELFTEST s31_mmu timing samples={d} ecall={d} cycles direct={d} ticks user={d} ticks added={d} cycles", .{
                    timing_samples, result.ecall_cycles, result.expected, result.actual, added_cycles,
                });
            }
            if (checks[index].run == tlb_refill_cycles) say(
                "SELFTEST s31_mmu tlb_refill one_page={d} cycles sixteen_pages={d} cycles",
                .{ result.expected, result.actual },
            );
        },
        .fail => {
            say("SELFTEST s31_mmu {s} FAIL {x} {x}", .{ name, result.expected, result.actual });
            const detail = result.detail;
            switch (detail.kind) {
                .none => {},
                .trap => say(
                    "trap pc={x} cause={x} value={x} expected={s}/{d}/{x} actual={s}/{d}/{x}",
                    .{ detail.pc, detail.cause, detail.value, detail.expected_trap.name(), detail.expected_trap.access, detail.expected_trap.address, detail.actual_trap.name(), detail.actual_trap.access, detail.actual_trap.address },
                ),
                .value => say("value pc={x} cause={x} value={x} expected={x} actual={x}", .{
                    detail.pc, detail.cause, detail.value, detail.expected_value, detail.actual_value,
                }),
            }
        },
        .pending => unreachable,
    }
}

pub fn main() void {
    watchdog(false);
    usb.init() catch |err| @panic(@errorName(err));
    timer.init();
    irq.enable_interrupts();

    if (journal.magic == magic and journal.next < checks.len and journal.armed == 1) {
        journal.results[journal.next] = .check(0, 0x4855_4e47); // HUNG
        journal.next += 1;
        journal.armed = 0;
    } else {
        journal.magic = magic;
        journal.next = 0;
        journal.armed = 0;
    }
    if (journal.next != 0) mmu.init();
    while (journal.next < checks.len) {
        const index = journal.next;
        journal.armed = 1;
        asm volatile ("fence iorw,iorw" ::: .{ .memory = true });
        watchdog(true);
        details[0] = .{};
        const result = checks[index].run() catch |err| failed(err);
        journal.results[index] = result;
        watchdog(false);
        journal.armed = 0;
        journal.next = index + 1;
        report(index, result);
    }
    while (true) {
        var pass: usize = 0;
        var fail: usize = 0;
        for (0..checks.len) |i| {
            const result = journal.results[i];
            report(i, result);
            switch (result.state) {
                .pass => pass += 1,
                .fail => fail += 1,
                .pending => unreachable,
            }
        }
        say("SELFTEST s31_mmu DONE pass={d} fail={d}", .{ pass, fail });
        hal.time.sleep_ms(3_000);
    }
}
