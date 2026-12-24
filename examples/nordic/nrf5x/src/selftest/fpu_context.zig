//! Holds known values in every FPU register while interrupts run, to detect a
//! handler that changes the FPU state of the code it interrupts.

/// Condition flags, the control bits and the exception flags of FPSCR
/// (Armv7-M ARM DDI0403E.e A2.5.3). The other bits are reserved.
const fpscr_mask: u32 = 0xf7c0_009f;
pub const fpscr_control_mask: u32 = 0x07c0_0000;
pub const fpscr_exception_mask: u32 = 0x0000_009f;

pub const Context = extern struct {
    s: [32]u32,
    fpscr: u32,

    pub fn init(seed: u32) Context {
        var context: Context = undefined;
        for (&context.s, 0..) |*value, i| value.* = seed ^ (@as(u32, @intCast(i)) *% 0x0101_0101);
        context.fpscr = seed & fpscr_mask;
        return context;
    }

    fn equal(a: *const Context, b: *const Context) bool {
        // By pointer: ReleaseSmall copies arrays byte by byte, which takes a
        // short handler longer than the rest of its work.
        for (&a.s, &b.s) |*x, *y| if (x.* != y.*) return false;
        return a.fpscr == b.fpscr;
    }
};

/// Loads `context`, spins for about four cycles per iteration, and returns
/// whether S0-S31 and FPSCR still hold it. Leaves FPSCR zero, which the calling
/// convention allows, so it must stay a call: LLVM reserves FPSCR and warns about
/// a clobber of it.
pub noinline fn hold(context: *const Context, iterations: u32) bool {
    var after: Context = undefined;
    var scratch = context.fpscr;
    var remaining = iterations;
    asm volatile (
        \\vldmia %[before], {s0-s31}
        \\vmsr fpscr, %[scratch]
        \\1:
        \\subs %[remaining], %[remaining], #1
        \\bne 1b
        \\vmrs %[scratch], fpscr
        \\vstmia %[after], {s0-s31}
        \\str %[scratch], [%[after], #128]
        \\mov %[scratch], #0
        \\vmsr fpscr, %[scratch]
        : [scratch] "+r" (scratch),
          [remaining] "+r" (remaining),
        : [before] "r" (context),
          [after] "r" (&after),
        : .{
          .d0 = true,
          .d1 = true,
          .d2 = true,
          .d3 = true,
          .d4 = true,
          .d5 = true,
          .d6 = true,
          .d7 = true,
          .d8 = true,
          .d9 = true,
          .d10 = true,
          .d11 = true,
          .d12 = true,
          .d13 = true,
          .d14 = true,
          .d15 = true,
          .cpsr = true,
          .memory = true,
        });
    return after.equal(context);
}

pub fn read_fpscr() u32 {
    return asm volatile ("vmrs %[value], fpscr"
        : [value] "=r" (-> u32),
    );
}

/// A foreground check to repeat while Nordic's interrupt handlers run.
pub const Canary = struct {
    rounds: u32 = 0,
    failures: u32 = 0,

    const context: Context = .init(0xa540_0015);

    /// Takes about 30 us at 64 MHz.
    pub fn run(self: *Canary) void {
        self.rounds +|= 1;
        if (!hold(&context, 400)) self.failures +|= 1;
    }

    pub fn passed(self: *const Canary) bool {
        return self.rounds != 0 and self.failures == 0;
    }
};
