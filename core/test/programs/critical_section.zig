//! Compiled for each CPU family by the core tests. tools/check_critical_section.zig reads the assembly.
const target = @import("builtin").cpu;
const cpu = @import("cpu");

var low: usize = 0;
var high: usize = 0;
var failures: usize = 0;

/// Stands for an interrupt handler that updates two variables together.
export fn update() void {
    low +%= 1;
    high +%= 1;
}

/// The compiler can move a load to the only path that uses its value. It must not leave the section.
export fn masked_loads(failed: bool) usize {
    cpu.interrupt.disable_interrupts();
    const first = low;
    const second = high;
    cpu.interrupt.enable_interrupts();
    if (failed) {
        @as(*volatile usize, &failures).* = 1;
        return 0;
    }
    return first ^ second;
}

fn loads_before(comptime barrier: fn () void) fn (bool) callconv(.c) usize {
    return struct {
        fn function(failed: bool) callconv(.c) usize {
            const first = low;
            const second = high;
            barrier();
            if (failed) {
                @as(*volatile usize, &failures).* = 1;
                return 0;
            }
            return first ^ second;
        }
    }.function;
}

/// Register bits that do not fit into the immediate operand of a CSR instruction.
const bits = 0x80;
const csr_accesses = struct {
    fn csrs() void {
        cpu.csr.mstatus.set_raw(bits);
    }
    fn csrc() void {
        cpu.csr.mstatus.clear_raw(bits);
    }
    fn csrw() void {
        cpu.csr.mstatus.write_raw(bits);
    }
    fn csrrs() void {
        _ = cpu.csr.mstatus.read_set_raw(bits);
    }
    fn csrrc() void {
        _ = cpu.csr.mstatus.read_clear_raw(bits);
    }
};

comptime {
    if (@hasDecl(cpu, "csr")) for (.{ "csrs", "csrc", "csrw", "csrrs", "csrrc" }) |name| {
        @export(&loads_before(@field(csr_accesses, name)), .{ .name = "loads_before_" ++ name });
    };
    // Cortex-M0 and M0+ have no FAULTMASK.
    if (target.arch == .thumb and target.has(.arm, .has_v7)) for (.{ "disable_fault_irq", "enable_fault_irq" }) |name| {
        @export(&loads_before(@field(cpu, name)), .{ .name = "loads_before_" ++ name });
    };
    for (.{ "fence", "dsb", "dmb", "isb" }) |name| {
        if (@hasDecl(cpu, name)) @export(&loads_before(@field(cpu, name)), .{ .name = "loads_before_" ++ name });
    }
}
