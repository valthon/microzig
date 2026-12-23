//! How much of a stack a run has left untouched: paint it at the start, and
//! count from its far end what still has the paint.
const microzig = @import("microzig");

/// The main stack of an image whose heap ends at `bottom`.
pub const Main = struct {
    bottom: usize,
    painted_to: usize,

    const paint_word: u32 = 0x8ab6_e529;

    pub noinline fn paint(bottom: usize) Main {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        // RISC-V frames have no red zone. Sample after the prologue and paint
        // strictly below sp, with interrupts masked until the stores finish.
        const sp = asm volatile ("mv %[sp], sp"
            : [sp] "=r" (-> usize),
            :
            : .{ .memory = true });
        var address = bottom;
        while (address < sp) : (address += @sizeOf(u32)) {
            const word: *volatile u32 = @ptrFromInt(address);
            word.* = paint_word;
        }
        return .{ .bottom = bottom, .painted_to = @max(bottom, sp) };
    }

    pub fn len(self: Main) usize {
        return @intFromPtr(microzig.utilities.end_of_stack) - self.bottom;
    }

    pub fn untouched(self: Main) usize {
        var address = self.bottom;
        while (address < self.painted_to) : (address += @sizeOf(u32)) {
            const word: *const volatile u32 = @ptrFromInt(address);
            if (word.* != paint_word) break;
        }
        return address - self.bottom;
    }
};
