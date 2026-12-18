const std = @import("std");
const microzig = @import("microzig");
const sleep_irq = @import("low_power_irq.zig");
const interrupt = microzig.interrupt;
const peripherals = microzig.chip.peripherals;

const CriticalSection = interrupt.CriticalSection;
const SIO = peripherals.SIO;
const PSM = peripherals.PSM;

pub const fifo = struct {
    /// Check if the FIFO has valid data for reading.
    pub fn is_read_ready() bool {
        return SIO.FIFO_ST.read().VLD == 1;
    }

    /// Read from the FIFO
    /// Will return null if it is empty.
    pub fn read() ?u32 {
        if (!is_read_ready())
            return null;

        return SIO.FIFO_RD.read().FIFO_RD;
    }

    /// Read from the FIFO, waiting for data if there is none.
    pub fn read_blocking() u32 {
        while (true) {
            if (read()) |value| return value;
            microzig.cpu.wfe();
        }
    }

    /// Read from the FIFO, and throw everything away.
    pub fn drain() void {
        while (read()) |_| {}
    }

    /// Check if the FIFO is ready to receive data.
    pub fn is_write_ready() bool {
        return SIO.FIFO_ST.read().RDY == 1;
    }

    /// Write to the FIFO
    /// You must check if there is space by calling is_write_ready
    pub fn write(value: u32) void {
        if (microzig.hal.get_cpu_id() == 0) {
            const cs = interrupt.enter_critical_section();
            defer cs.leave();
            _ = push_to_core1(value, false);
        } else {
            push(value);
        }
    }

    fn push(value: u32) void {
        SIO.FIFO_WR.write(.{ .FIFO_WR = value });
        microzig.cpu.sev();
    }

    /// Write to the FIFO, waiting for room if it is full.
    pub fn write_blocking(value: u32) void {
        while (!is_write_ready())
            std.mem.doNotOptimizeAway(value);

        write(value);
    }
};

// RP2040 §2.4.6: the MPU region consumes 256 bytes at the bottom of
// the stack. Align the allocation so linker placement cannot change the
// usable space above the guard. Leave room for park's interrupt snapshot
// and the launch wrapper and exception frames.
var core1_stack: [256]u32 align(256) = undefined;

pub const Core1State = @import("low_power_plan.zig").Core1State;
pub var core1_state: Core1State = .bootrom_wait;

const unpark_word: u32 = 0x7061726b;
const core1_fifo_irq: microzig.cpu.Interrupt = if (microzig.hal.compatibility.chip == .RP2040)
    .SIO_IRQ_PROC1
else
    .SIO_IRQ_FIFO;

pub fn get_core1_state() Core1State {
    return @atomicLoad(Core1State, &core1_state, .acquire);
}

/// Stop core 1 in WFI until woken through the FIFO by core 0. The two
/// cores reserve the FIFO for this handshake while core 1 is parked.
/// Returns null for the unpark word or the verbatim value of any other word.
pub fn park() error{Busy}!?u32 {
    if (microzig.hal.get_cpu_id() != 1 or sleep_irq.in_isr()) return error.Busy;
    const cs = interrupt.enter_critical_section();
    defer {
        _ = @cmpxchgStrong(Core1State, &core1_state, .parked, .unparking, .acq_rel, .acquire);
        cs.leave();
        while (true) {
            const state = get_core1_state();
            if (state != .fifo_push and
                @cmpxchgStrong(Core1State, &core1_state, state, .running, .release, .monotonic) == null) break;
            microzig.cpu.nop();
        }
    }

    // The FIFO IRQ is the OR of VLD, ROE and WOF (RP2040 §2.3.1.4,
    // RP2350 §3.1.5). Preserve old errors for the application.
    const status = SIO.FIFO_ST.read();
    if (status.ROE == 1 or status.WOF == 1 or sleep_irq.forced(core1_fifo_irq)) return error.Busy;
    if (fifo.read()) |word| return word;

    var saved = sleep_irq.Snapshot.capture();
    saved.check_local(false, false) catch return error.Busy;
    saved.disable_non_wake();
    defer saved.restore();
    saved.check_local(false, true) catch return error.Busy;
    sleep_irq.clear_pending(core1_fifo_irq);
    sleep_irq.enable(core1_fifo_irq);
    defer microzig.cpu.interrupt.disable(core1_fifo_irq);
    saved.prepare_sleep(true) catch return error.Busy;
    // Reserve publication against a send to the still-running core.
    while (@cmpxchgStrong(Core1State, &core1_state, .running, .parking, .acq_rel, .acquire) != null)
        microzig.cpu.nop();
    if (fifo.read()) |word| {
        if (!fifo.is_read_ready()) sleep_irq.clear_pending(core1_fifo_irq);
        return if (word == unpark_word) null else word;
    }
    @atomicStore(Core1State, &core1_state, .parked, .release);

    while (true) {
        // On Arm a stale FIFO exception stays pending while masked. Clear
        // it before sampling VLD, so a word arriving during the clear is
        // read below or asserts the IRQ again. SIO FIFO has no INTF register.
        sleep_irq.clear_pending(core1_fifo_irq);
        const fifo_status = SIO.FIFO_ST.read();
        if (fifo_status.ROE != 0 or fifo_status.WOF != 0) return error.Busy;
        if (fifo.read()) |word| {
            // A second FIFO word keeps the line asserted for the application.
            if (!fifo.is_read_ready()) sleep_irq.clear_pending(core1_fifo_irq);
            return if (word == unpark_word) null else word;
        }
        sleep_irq.wait();
    }
}

/// Send one unpark word from core 0 without waiting for FIFO space.
pub fn unpark() error{Busy}!void {
    if (microzig.hal.get_cpu_id() != 0 or sleep_irq.in_isr()) return error.Busy;
    const cs = interrupt.enter_critical_section();
    defer cs.leave();
    if (!push_to_core1(unpark_word, true)) return error.Busy;
}

// Called under core 0's interrupt mask, so Check cannot preempt a push.
fn push_to_core1(value: u32, require_parked: bool) bool {
    while (true) {
        const state = get_core1_state();
        if (require_parked and state != .parked) return false;
        switch (state) {
            .bootrom_wait => break,
            .parking, .fifo_push => microzig.cpu.nop(),
            .parked, .running, .unparking => {
                const reserved: Core1State = if (state == .parked) .unparking else .fifo_push;
                if (@cmpxchgStrong(Core1State, &core1_state, state, reserved, .acq_rel, .acquire) != null) continue;
                if (state == .parked and !fifo.is_write_ready()) {
                    _ = @cmpxchgStrong(Core1State, &core1_state, .unparking, .parked, .release, .monotonic);
                    return false;
                }
                fifo.push(value);
                if (reserved == .fifo_push) @atomicStore(Core1State, &core1_state, state, .release);
                return true;
            },
        }
    }
    fifo.push(value);
    return true;
}

/// Runs `entrypoint` on the second core.
pub fn launch_core1(entrypoint: *const fn () void) void {
    launch_core1_with_stack(entrypoint, &core1_stack);
}

extern const _external_interrupt_table: usize; // For riscv only

pub fn launch_core1_with_stack(entrypoint: *const fn () void, stack: []u32) void {
    // TODO: disable SIO interrupts
    const wrapper = if (microzig.hal.compatibility.arch != .riscv) &struct {
        // Account for the four arguments that are passed to the wrapper in registers so
        // we can get the three we put on the stack.
        fn _wrapper(_: u32, _: u32, _: u32, _: u32, entry: u32, stack_base: [*]u32, stack_top: usize) callconv(.c) void {
            // Reserve any MPU guard inside the caller's buffer. A very small
            // buffer may not fit a guard plus the active wrapper frames.
            if (@hasDecl(microzig.cpu, "protect_main_stack")) {
                _ = microzig.cpu.protect_main_stack(@intFromPtr(stack_base), stack_top);
            }
            if (microzig.hal.compatibility.chip == .RP2350) {
                if (microzig.options.cpu.enable_fpu) {
                    microzig.cpu.enable_fpu();
                }

                if (microzig.options.hal.use_dcp) {
                    microzig.hal.enable_dcp();
                }
            }
            // Launch owns the bootrom exchange. A sticky FIFO error left by
            // that exchange is not a fault from the new application's FIFO.
            SIO.FIFO_ST.write_raw(0xc);
            @as(*const fn () void, @ptrFromInt(entry))();
        }
    }._wrapper else &struct {
        // Account for the eight arguments that are passed to the wrapper in registers so
        // we can get the two we put on the stack,
        fn _wrapper(_: u32, _: u32, _: u32, _: u32, _: u32, _: u32, _: u32, _: u32, entry: u32, stack_base: [*]u32) callconv(.c) void {
            // TODO: protect stack using MPU
            _ = stack_base;
            // Launch owns the bootrom exchange. A sticky FIFO error left by
            // that exchange is not a fault from the new application's FIFO.
            SIO.FIFO_ST.write_raw(0xc);
            @as(*const fn () void, @ptrFromInt(entry))();
        }
    }._wrapper;

    // RP2040 CAS uses the runtime's SIO atomics lock. Take it on core 0
    // while forcing PROC1 off so core 1 cannot be reset holding it
    // (RP2040 §2.3.1.3 and §2.13.3).
    {
        const atomic_guard: ?CriticalSection = if (microzig.hal.compatibility.chip == .RP2040)
            Spinlock.atomics.lock_irq()
        else
            null;
        defer if (atomic_guard) |cs| Spinlock.atomics.unlock_irq(cs);
        PSM.FRCE_OFF.modify(.{ .PROC1 = 1 });
        while (PSM.FRCE_OFF.read().PROC1 != 1) microzig.cpu.nop();
        if (atomic_guard != null) while (PSM.DONE.read().PROC1 != 0) microzig.cpu.nop();
    }
    PSM.FRCE_OFF.modify(.{ .PROC1 = 0 });

    @atomicStore(Core1State, &core1_state, .running, .release);

    // Keep SP eight-byte aligned when adding the ARM wrapper's third argument.
    const argument_words: usize = if (microzig.hal.compatibility.arch == .riscv) 2 else 4;
    stack[stack.len - argument_words] = @intFromPtr(entrypoint);
    stack[stack.len - argument_words + 1] = @intFromPtr(stack.ptr);
    if (microzig.hal.compatibility.arch != .riscv)
        stack[stack.len - argument_words + 2] = @intFromPtr(stack.ptr) + stack.len * @sizeOf(u32);

    // calculate top of the stack
    const stack_ptr: u32 =
        @intFromPtr(stack.ptr) +
        (stack.len - argument_words) * @sizeOf(u32); // account for wrapper arguments

    // after resetting core1 is waiting for this specific sequence

    const cmds: [6]u32 = .{
        0,
        0,
        1,
        if (microzig.hal.compatibility.arch == .riscv)
            microzig.cpu.csr.mtvec.read_raw()
        else
            microzig.cpu.peripherals.scb.VTOR,
        stack_ptr,
        @intFromPtr(wrapper),
    };

    var seq: usize = 0;
    while (seq < cmds.len) {
        const cmd = cmds[seq];
        if (cmd == 0) {
            // always drain the fifo before sending zero
            fifo.drain();
            microzig.cpu.sev();
        }

        fifo.write_blocking(cmd);
        // the second core should respond with the same value, if it doesn't lets start over
        seq = if (cmd == fifo.read_blocking()) seq + 1 else 0;
    }
}

/// Manage the state of hardware spinlocks.
/// Usage example:
///     var lock = Spinlock.init(5);
///     . . .
///     {
///         lock.lock();
///         defer lock.unlock();
///         . . .
///     }
///
pub const Spinlock = struct {
    // Reserved spinlocks
    pub const pio = init(29);
    pub const atomics = init(30);
    pub const mutexes = init(31);

    lock_reg: *volatile Register,

    // RP2040 §2.3.1.3 and RP2350 §3.1.4: each lock occupies one word.
    const Register = @TypeOf(SIO.SPINLOCK0);
    const registers: *volatile [32]Register = @ptrCast(&SIO.SPINLOCK0);

    /// Returns an initialized Spinlock struct.
    /// Parameters:
    ///   lock_num - the index of the hardware spinlock to use
    ///
    /// Note: Spinlocks 26 through 31 are reserved for use by microzig.
    pub fn init(lock_num: u5) Spinlock {
        return .{ .lock_reg = &registers[lock_num] };
    }

    /// Returns the index of the spinlock.
    pub fn number(self: Spinlock) u5 {
        return @intCast((@intFromPtr(self.lock_reg) - @intFromPtr(registers)) / @sizeOf(Register));
    }

    /// Try to lock the spinlock. If the spinlock is already locked, returns false
    /// otherwise locks the spinlock and returns true.
    pub inline fn try_lock(self: Spinlock) bool {
        return self.lock_reg.read().SPINLOCK0 != 0;
    }

    /// Lock the spinlock. If the spinlock is already locked, busy wait until
    pub fn lock(self: Spinlock) void {
        while (!self.try_lock()) {}
    }

    /// Returns true if the spinlock is locked
    pub fn is_locked(self: Spinlock) bool {
        const bit = @as(u32, 1) << self.number();
        return (Spinlock.lock_status() & bit) != 0;
    }

    /// Unlock the spinlock
    pub fn unlock(self: Spinlock) void {
        self.lock_reg.write_raw(0);
    }

    /// Returns bitmap of currently locked spinlocks
    pub fn lock_status() u32 {
        return SIO.SPINLOCK_ST.read().SPINLOCK_ST;
    }

    /// Disable interrupts and lock the spinlock.
    pub fn lock_irq(self: Spinlock) CriticalSection {
        const critical_section = interrupt.enter_critical_section();
        self.lock();
        return critical_section;
    }

    /// Unlock the spinlock and restore interrupts.
    pub fn unlock_irq(self: Spinlock, critical_section: CriticalSection) void {
        self.unlock();
        critical_section.leave();
    }
};

test "default core 1 stack fits the RP2040 MPU guard and worker frames" {
    const guard_bytes = 256;
    try std.testing.expect(@intFromPtr(&core1_stack) % guard_bytes == 0);
    try std.testing.expect(@sizeOf(@TypeOf(core1_stack)) - guard_bytes >= 512);
}
