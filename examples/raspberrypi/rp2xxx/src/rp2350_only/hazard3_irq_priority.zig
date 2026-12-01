//! On-target check of Hazard3 external interrupt priorities on the RP2350.
//!
//! 1. Writes a distinct priority to every RP2350 IRQ, reads each one back, then rewrites one IRQ
//!    per `MEIPRA` window and checks that the other three fields of the window are unchanged.
//! 2. Forces pairs of spare IRQs (`SPAREIRQ_IRQ_0` to `SPAREIRQ_IRQ_5`, IRQs 46 to 51) pending with
//!    interrupts masked, unmasks, and checks that the one with the higher priority runs first.
//!    With equal priorities the lower-numbered IRQ wins (RP2350 datasheet,
//!    Table 431, `MEINEXT`), so each pair puts the higher priority on the higher number.
//!
//! The result is reported over RTT as `HAZARD3 IRQ PRIORITY PASS` or `... FAIL`.
const std = @import("std");
const microzig = @import("microzig");

const cpu_interrupt = microzig.cpu.interrupt;
const Interrupt = microzig.cpu.Interrupt;
const Priority = cpu_interrupt.Priority;

const rtt = microzig.cpu.rtt.RTT(.{});

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{
    .log_level = .info,
    .logFn = log,
});

pub const microzig_options: microzig.Options = .{
    .interrupts = .{
        .SPAREIRQ_IRQ_0 = .{ .c = spare_0 },
        .SPAREIRQ_IRQ_1 = .{ .c = spare_1 },
        .SPAREIRQ_IRQ_2 = .{ .c = spare_2 },
        .SPAREIRQ_IRQ_3 = .{ .c = spare_3 },
        .SPAREIRQ_IRQ_4 = .{ .c = spare_4 },
        .SPAREIRQ_IRQ_5 = .{ .c = spare_5 },
    },
};

comptime {
    _ = microzig.export_startup();
}

/// Highest IRQ number on the RP2350 (`SPAREIRQ_IRQ_5` in the generated RP2350 registers).
const last_irq = 51;

const spare_irqs = [_]Interrupt{ .SPAREIRQ_IRQ_0, .SPAREIRQ_IRQ_1, .SPAREIRQ_IRQ_2, .SPAREIRQ_IRQ_3, .SPAREIRQ_IRQ_4, .SPAREIRQ_IRQ_5 };

var order: [2]u8 = undefined;
var order_len: usize = 0;

fn record(comptime int: Interrupt) void {
    cpu_interrupt.clear_pending(int);
    if (order_len < order.len) order[order_len] = @backingInt(int);
    order_len += 1;
}

fn spare_0() callconv(.c) void {
    record(.SPAREIRQ_IRQ_0);
}
fn spare_1() callconv(.c) void {
    record(.SPAREIRQ_IRQ_1);
}
fn spare_2() callconv(.c) void {
    record(.SPAREIRQ_IRQ_2);
}
fn spare_3() callconv(.c) void {
    record(.SPAREIRQ_IRQ_3);
}
fn spare_4() callconv(.c) void {
    record(.SPAREIRQ_IRQ_4);
}
fn spare_5() callconv(.c) void {
    record(.SPAREIRQ_IRQ_5);
}

fn log(
    comptime level: std.log.Level,
    comptime scope: @TypeOf(.EnumLiteral),
    comptime format: []const u8,
    args: anytype,
) void {
    _ = scope;
    var buffer: [160]u8 = undefined;
    const line = std.mem.print(&buffer, level.asText() ++ ": " ++ format ++ "\r\n", args) catch
        "RTT log line too long\r\n";
    _ = rtt.write(0, line);
}

fn pattern(num: u7, salt: u4) Priority {
    return @fromBackingInt(@as(u4, @truncate(num *% 7 +% salt)));
}

fn check_readback(salt: u4) u32 {
    var failures: u32 = 0;
    for (0..last_irq + 1) |n| {
        const num: u7 = @intCast(n);
        cpu_interrupt.set_priority(@fromBackingInt(num), pattern(num, salt));
    }
    for (0..last_irq + 1) |n| {
        const num: u7 = @intCast(n);
        const got = cpu_interrupt.get_priority(@fromBackingInt(num));
        if (got != pattern(num, salt)) {
            std.log.err("IRQ {d}: wrote {d}, read {d}", .{ num, @backingInt(pattern(num, salt)), @backingInt(got) });
            failures += 1;
        }
    }
    return failures;
}

fn check_neighbours() u32 {
    var failures: u32 = 0;
    failures += check_readback(3);
    var window: u7 = 0;
    while (window * 4 <= last_irq) : (window += 1) {
        for (0..4) |slot| {
            const target: u7 = window * 4 + @as(u7, @intCast(slot));
            if (target > last_irq) break;
            const new = pattern(target, 11);
            cpu_interrupt.set_priority(@fromBackingInt(target), new);
            for (0..4) |other_slot| {
                const other: u7 = window * 4 + @as(u7, @intCast(other_slot));
                if (other > last_irq) break;
                const expected = if (other_slot <= slot) pattern(other, 11) else pattern(other, 3);
                const got = cpu_interrupt.get_priority(@fromBackingInt(other));
                if (got != expected) {
                    std.log.err("after IRQ {d}: IRQ {d} reads {d}, expected {d}", .{ target, other, @backingInt(got), @backingInt(expected) });
                    failures += 1;
                }
            }
        }
    }
    return failures;
}

fn run_pair(low: Interrupt, high: Interrupt, low_priority: Priority, high_priority: Priority) u32 {
    microzig.cpu.interrupt.disable_interrupts();
    cpu_interrupt.set_priority(low, low_priority);
    cpu_interrupt.set_priority(high, high_priority);
    order_len = 0;
    cpu_interrupt.set_pending(low);
    cpu_interrupt.set_pending(high);
    cpu_interrupt.enable(low);
    cpu_interrupt.enable(high);
    microzig.cpu.interrupt.enable_interrupts();
    var spin: u32 = 0;
    while (@as(*volatile usize, &order_len).* < 2 and spin < 100_000) : (spin += 1) {}
    microzig.cpu.interrupt.disable_interrupts();
    cpu_interrupt.disable(low);
    cpu_interrupt.disable(high);

    const expected = [2]u8{ @backingInt(high), @backingInt(low) };
    if (order_len != 2 or !std.mem.eql(u8, &order, &expected)) {
        std.log.err("IRQ {d} (priority {d}) vs IRQ {d} (priority {d}): ran {d} handlers, order {any}", .{
            @backingInt(low), @backingInt(low_priority),            @backingInt(high), @backingInt(high_priority),
            order_len,        order[0..@min(order_len, order.len)],
        });
        return 1;
    }
    std.log.info("IRQ {d} (priority {d}) ran before IRQ {d} (priority {d})", .{
        @backingInt(high), @backingInt(high_priority), @backingInt(low), @backingInt(low_priority),
    });
    return 0;
}

pub fn main() void {
    rtt.init();
    microzig.cpu.interrupt.core.enable(.MachineExternal);

    var failures: u32 = 0;
    failures += check_readback(0);
    failures += check_readback(5);
    failures += check_neighbours();
    std.log.info("read-back and neighbour checks: {d} failures", .{failures});

    // Reset every IRQ to priority 0 before the ordering checks.
    for (0..last_irq + 1) |n| cpu_interrupt.set_priority(@fromBackingInt(@as(u7, @intCast(n))), .lowest);

    // A higher priority on the higher number reverses the default lowest-number-first order.
    // 46 and 47 share a window; 47 and 50 have bit 2 of the number set.
    failures += run_pair(spare_irqs[0], spare_irqs[1], .lowest, @fromBackingInt(1));
    failures += run_pair(spare_irqs[0], spare_irqs[4], @fromBackingInt(7), @fromBackingInt(8));
    failures += run_pair(spare_irqs[1], spare_irqs[5], @fromBackingInt(14), .highest);
    failures += run_pair(spare_irqs[2], spare_irqs[3], @fromBackingInt(3), @fromBackingInt(12));

    if (failures == 0) {
        std.log.info("HAZARD3 IRQ PRIORITY PASS", .{});
    } else {
        std.log.err("HAZARD3 IRQ PRIORITY FAIL: {d} failures", .{failures});
    }
    while (true) {}
}
