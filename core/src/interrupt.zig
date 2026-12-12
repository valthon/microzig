const builtin = @import("builtin");
const microzig = @import("microzig.zig");

/// Unmasks the given interrupt and enables its execution.
/// Note that interrupts must be globally enabled with `enable_interrupts()` as well.
pub inline fn enable(comptime interrupt: anytype) void {
    microzig.cpu.interrupt.enable(interrupt);
}

/// Masks the given interrupt and disables its execution.
pub inline fn disable(comptime interrupt: anytype) void {
    microzig.cpu.interrupt.disable(interrupt);
}

/// Returns true when the given interrupt is unmasked.
pub inline fn is_enabled(comptime interrupt: anytype) bool {
    _ = interrupt;
    @compileError("not implemented yet!");
}

/// *Set Enable Interrupt*, will enable interrupts globally, but keep the masking done via
/// `enable` and `disable` intact.
pub inline fn enable_interrupts() void {
    microzig.cpu.interrupt.enable_interrupts();
}

/// *Clear Enable Interrupt*, will disable interrupts globally, but keep the masking done via
/// `enable` and `disable` intact.
pub inline fn disable_interrupts() void {
    microzig.cpu.interrupt.disable_interrupts();
}

/// Returns true, when interrupts are globally enabled via `sei()`.
pub inline fn globally_enabled() bool {
    return microzig.cpu.interrupt.globally_enabled();
}

/// Enters a critical section and disables interrupts globally.
/// Call `.leave()` on the return value to restore the previous state.
pub fn enter_critical_section() CriticalSection {
    const section = CriticalSection{
        .enable_on_leave = globally_enabled(),
    };
    disable_interrupts();
    return section;
}

/// A critical section structure that allows restoring the interrupt
/// status that was set before entering.
pub const CriticalSection = struct {
    enable_on_leave: bool,

    /// Leaves the critical section and restores the interrupt state.
    pub fn leave(self: @This()) void {
        if (self.enable_on_leave) {
            enable_interrupts();
        }
    }
};

// defined for regz
pub const Handler = extern union {
    naked: *const fn () callconv(.naked) void,
    c: *const fn () callconv(.c) void,
};

// defined for regz
pub const unhandled: Handler = .{
    .c = struct {
        pub fn unhandled() callconv(.c) void {
            @panic("unhandled interrupt");
        }
    }.unhandled,
};

/// No-op mutex for unit testing (avoids interrupt function dependencies)
pub const TestMutex = struct {
    pub fn init(params: anytype) TestMutex {
        _ = params;
        return .{};
    }
    pub fn try_lock(self: *TestMutex) bool {
        _ = self;
        return true;
    }
    pub fn lock(self: *TestMutex) void {
        _ = self;
    }
    pub fn unlock(self: *TestMutex) void {
        _ = self;
    }
};

/// Return the mutex type to use.  If a target provides its own mutex type
/// in its HAL, use that; otherwise, use the default `CriticalSectionMutex`.
///
/// Create a mutex instance with `var aMutex = Mutex.init(.{});`.
///
/// Lock it (blocking) with `aMutex.lock();`,
/// try to lock it (non-blocking) with `const success: bool = aMutex.try_lock();`,
/// and unlock it with `aMutex.unlock();`.
///
pub const Mutex = if (builtin.is_test)
    TestMutex
else if (microzig.config.has_hal and @hasDecl(microzig.hal, "mutex") and @hasDecl(microzig.hal.mutex, "Mutex"))
    microzig.hal.mutex.Mutex
else
    CriticalSectionMutex;

/// This is an implementation of a mutex that simply wraps the critical section
/// functionality.
///
pub const CriticalSectionMutex = struct {
    critical_section: ?CriticalSection = null,

    /// Initialize the mutex.
    /// Parameters:
    /// - `params`: Mutex configuration parameters. (ignored)
    pub fn init(params: anytype) CriticalSectionMutex {
        _ = params;
        return .{};
    }

    /// Try to lock the mutex.
    /// If the mutex was already locked return false.
    pub fn try_lock(self: *CriticalSectionMutex) bool {
        const cs = enter_critical_section();
        if (self.critical_section != null) {
            cs.leave();
            return false;
        }
        self.critical_section = cs;
        return true;
    }

    /// Makes sure the mutex is locked.
    /// If this function is called from within a block of code that already
    /// held the mutex it will panic.
    pub fn lock(self: *CriticalSectionMutex) void {
        if (!self.try_lock()) @panic("mutex already locked");
    }

    /// Unlocks the mutex.
    pub fn unlock(self: *CriticalSectionMutex) void {
        const maybe_cs = self.critical_section;
        self.critical_section = null;
        if (maybe_cs) |cs| {
            cs.leave();
        }
    }
};

/// Select timing for a HAL that participates in the application's measurement.
/// Keep the regular entry points intact, including their debug metadata, for
/// firmware formats that embed a hash of the full ELF.
pub fn critical_sections(comptime site: anytype) type {
    const root = @import("root");
    if (!@hasDecl(root, "critical_section_timing")) return @This();
    const hook = root.critical_section_timing;
    return if (@hasDecl(hook, "record_site"))
        TimedCriticalSections(site, hook, @This())
    else
        LegacyTimedCriticalSections(site, hook);
}

const enter_untimed_section = enter_critical_section;

fn LegacyTimedCriticalSections(comptime site: anytype, comptime hook: type) type {
    return struct {
        const Section = struct {
            section: CriticalSection,
            address: usize,
            start: u32,

            pub fn leave(self: @This()) void {
                self.section.leave();
                const elapsed = hook.cycles() -% self.start;
                // An interrupt just outside the masked window can lengthen the interval.
                // The hook owns synchronization across contexts.
                hook.record(site, self.address, elapsed);
            }
        };

        // Keep a real call in the image so its return address identifies the site.
        pub noinline fn enter_critical_section() Section {
            const address = @returnAddress();
            const start = hook.cycles();
            const section = enter_untimed_section();
            return .{ .section = section, .address = address, .start = start };
        }
    };
}

fn TimedCriticalSections(comptime site: anytype, comptime hook: type, comptime interrupts: type) type {
    return struct {
        const Section = struct {
            section: interrupts.CriticalSection,
            start: u32,

            pub inline fn leave(self: @This()) void {
                asm volatile ("" ::: .{ .memory = true });
                const elapsed = hook.cycles() -% self.start;
                hook.record_site(site, elapsed, self.section.enable_on_leave);
                @call(.always_inline, interrupts.CriticalSection.leave, .{self.section});
            }
        };

        pub inline fn enter_critical_section() Section {
            const section = @call(.always_inline, interrupts.enter_critical_section, .{});
            const start = hook.cycles();
            // A counter read need not order the section's memory accesses.
            asm volatile ("" ::: .{ .memory = true });
            return .{ .section = section, .start = start };
        }
    };
}

test "indexed critical sections sample and record before restoring the mask" {
    const testing = @import("std").testing;
    const Site = enum { outer, inner };
    const Fake = struct {
        var enabled = true;
        var counter: u32 = 0;
        var lengths: [2]u32 = @splat(0);
        var restores: [2]bool = @splat(false);

        const CriticalSection = struct {
            enable_on_leave: bool,

            fn leave(self: @This()) void {
                enabled = self.enable_on_leave;
            }
        };

        fn enter_critical_section() @This().CriticalSection {
            const previous = enabled;
            enabled = false;
            return .{ .enable_on_leave = previous };
        }

        fn cycles() u32 {
            testing.expect(!enabled) catch unreachable;
            counter +%= 1;
            return counter;
        }

        pub fn record_site(comptime site: Site, elapsed: u32, restore: bool) void {
            testing.expect(!enabled) catch unreachable;
            lengths[@backingInt(site)] = elapsed;
            restores[@backingInt(site)] = restore;
        }
    };
    const outer = TimedCriticalSections(Site.outer, Fake, Fake).enter_critical_section();
    const inner = TimedCriticalSections(Site.inner, Fake, Fake).enter_critical_section();
    inner.leave();
    try testing.expect(!Fake.enabled);
    outer.leave();
    try testing.expect(Fake.enabled);
    try testing.expectEqual([2]u32{ 3, 1 }, Fake.lengths);
    try testing.expectEqual([2]bool{ true, false }, Fake.restores);
}
