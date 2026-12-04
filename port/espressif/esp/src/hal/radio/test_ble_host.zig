//! Hardware-free MicroZig configuration for the BLE-only OSI scheduler test.
const std = @import("std");

pub const config = .{ .chip_name = @import("test-ble-options").chip_name };
pub const ble_scheduler_test = {};
pub const drivers = @import("drivers");

const hal = @import("hal-under-test");
const Radios = @TypeOf((hal.radio.Options{}).radios);

pub const options = .{ .hal = .{
    .radio = .{ .radios = Radios{ .wifi = false, .ble = true } },
    .rtos = .{
        .enable = true,
        .priority_bits = 4,
        .ready_queue_force_no_buckets = false,
        .preempt_same_priority_tasks_on_tick = true,
        .paint_stack_byte = @as(?u8, 0xa5),
        .tick_freq = hal.rtos.TickFrequency.from_hz(@import("test-ble-options").tick_hz),
        .cpu_interrupt = struct {
            pub fn set_pending(_: bool) void {}
        },
    },
} };

pub const radio_test = struct {
    pub const Mutex = struct {
        inner: std.Io.Mutex = .init,

        pub fn lock(self: *@This()) void {
            self.inner.lockUncancelable(std.testing.io);
        }

        pub fn unlock(self: *@This()) void {
            self.inner.unlock(std.testing.io);
        }
    };
    pub var clock_source: u2 = 1;
    pub var in_isr = false;
    pub var on_unmask: ?*const fn () void = null;
    pub var npl_clock_ticks: u52 = 0;
};

pub const interrupt = struct {
    var depth: usize = 0;

    pub fn globally_enabled() bool {
        return depth == 0;
    }

    pub fn enter_critical_section() @This() {
        depth += 1;
        return .{};
    }

    pub fn leave(_: @This()) void {
        depth -= 1;
        if (depth == 0) {
            if (radio_test.on_unmask) |callback| callback();
        }
    }
};

pub const cpu = struct {
    pub const Interrupt = enum { interrupt30 };

    pub const interrupt = struct {
        pub const Source = enum(u7) { _ };
        var enabled = true;

        pub fn globally_enabled() bool {
            return enabled;
        }

        pub fn disable_interrupts() void {
            enabled = false;
        }

        pub fn enable_interrupts() void {
            enabled = true;
        }
    };
};
