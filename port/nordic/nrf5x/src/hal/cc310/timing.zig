//! Isolate one instruction's issue and completion waits for the board bench.
const core = @import("core.zig");
const pka = @import("pka.zig");

pub fn Bench(comptime Driver: type) type {
    return struct {
        pub const Opcode = pka.Opcode;
        pub const modulus = pka.modulus;

        pub fn opcode(comptime op: Opcode, left: u256, right: u256) core.Error!u32 {
            const Action = struct {
                fn run(ctx: Driver.CallContext, a: u256, b: u256, elapsed: *u32) core.Error!void {
                    const hw = try pka.Engine(Driver).init(ctx);
                    try hw.load(4, &pka.words(a));
                    try hw.load(5, &pka.words(b));
                    const start = Driver.bus.cycles();
                    try hw.issue(op, 6, 4, if (op == .mask) 2 else 5);
                    elapsed.* = Driver.bus.cycles() -% start;
                }
            };
            var cycles: u32 = undefined;
            try Driver.call(.invert, Action.run, .{ left, right, &cycles });
            return cycles;
        }
    };
}
