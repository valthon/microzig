const std = @import("std");
const microzig = @import("microzig");
const irq = microzig.cpu.interrupt;

/// Call on core 0 with interrupts masked through route installation.
pub fn check_available(source: irq.Source, line: microzig.cpu.Interrupt) error{ InvalidInterrupt, Busy }!void {
    const number = @backingInt(line);
    if (number == 0 or number == 6) return error.InvalidInterrupt;
    if (irq.is_enabled(line) or irq.get_mapped_interrupt(source) != null) return error.Busy;
    for (std.meta.tags(irq.Source)) |candidate| {
        if (irq.get_mapped_interrupt(candidate) == line) return error.Busy;
    }
}
