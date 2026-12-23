//! The machine performance counter as a CPU cycle counter.
const csr = @import("microzig").cpu.csr;

pub fn start() void {
    csr.mpcmr.write(.{ .count_en = 0, .count_sat = 0 });
    csr.mpcer.write(.{ .cycle = 1 });
    csr.mpccr.write_raw(0);
    csr.mpcmr.write(.{ .count_en = 1, .count_sat = 0 });
}

pub inline fn read() u32 {
    return csr.mpccr.read_raw();
}
