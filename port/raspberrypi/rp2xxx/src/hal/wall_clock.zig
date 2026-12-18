//! Application access to the wake timers. The low-power transaction uses
//! the underlying drivers directly, including while it retries restoration.
const microzig = @import("microzig");
const lp = @import("low_power.zig");
const calendar = @import("rtc.zig");
const always_on = @import("always_on_timer.zig");

fn mutate(comptime tick_source: bool, comptime write: anytype, args: anytype) !void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    try lp.check_wake_configuration(tick_source);
    return @call(.auto, write, args);
}

pub const Calendar = struct {
    pub const DateTime = calendar.DateTime;
    pub const get_datetime = calendar.get_datetime;
    pub const wait_bound = calendar.wait_bound;

    pub fn apply(comptime clocks: @import("clocks.zig").config.Global) error{ Busy, Timeout }!void {
        const Apply = struct {
            fn run() error{Timeout}!void {
                return calendar.apply(clocks);
            }
        };
        return mutate(false, Apply.run, .{});
    }

    pub fn enable() error{ Busy, Timeout }!void {
        return mutate(false, calendar.enable, .{});
    }

    pub fn disable() error{ Busy, Timeout }!void {
        return mutate(false, calendar.disable, .{});
    }

    pub fn set_datetime(value: DateTime) error{Busy}!void {
        return mutate(false, calendar.set_datetime, .{value});
    }

    pub const alarm = struct {
        pub const Config = calendar.alarm.Config;
        pub fn configure(config: Config) error{ Busy, Timeout }!void {
            return mutate(false, calendar.alarm.configure, .{config});
        }
        pub fn configure_bounded(config: Config, max_reads: u32) error{ Busy, Timeout }!void {
            return mutate(false, calendar.alarm.configure_bounded, .{ config, max_reads });
        }
        pub fn enable() error{ Busy, Timeout }!void {
            return mutate(false, calendar.alarm.enable, .{});
        }
        pub fn disable() error{ Busy, Timeout }!void {
            return mutate(false, calendar.alarm.disable, .{});
        }
        pub fn disable_bounded(max_reads: u32) error{ Busy, Timeout }!void {
            return mutate(false, calendar.alarm.disable_bounded, .{max_reads});
        }
    };

    pub const irq = struct {
        pub fn enable() error{Busy}!void {
            return mutate(false, calendar.irq.enable, .{});
        }
        pub fn disable() error{Busy}!void {
            return mutate(false, calendar.irq.disable, .{});
        }
    };
};

pub const AlwaysOn = struct {
    pub const ClockSource = always_on.ClockSource;
    pub const get_clock_source = always_on.get_clock_source;
    pub const clock_switch_pending = always_on.clock_switch_pending;
    pub const get_use_1hz_clock = always_on.get_use_1hz_clock;
    pub const get_lposc_frequency = always_on.get_lposc_frequency;
    pub const get_xosc_frequency = always_on.get_xosc_frequency;
    pub const get_time = always_on.get_time;
    pub const is_enabled = always_on.is_enabled;

    pub fn disable() error{Busy}!void {
        return mutate(true, always_on.disable, .{});
    }

    pub const Timer = struct {
        requested_source: ClockSource = .lposc,
        requested_1hz_sync: bool = false,

        fn configuration(self: Timer) always_on.Timer {
            return .{ .requested_source = self.requested_source, .requested_1hz_sync = self.requested_1hz_sync };
        }

        pub fn set_clock_source(self: *Timer, source: ClockSource) error{Busy}!void {
            var config = self.configuration();
            try mutate(true, always_on.Timer.set_clock_source, .{ &config, source });
            self.requested_source = config.requested_source;
        }
        pub fn set_use_1hz_clock(self: *Timer, enabled: bool) error{Busy}!void {
            var config = self.configuration();
            try mutate(true, always_on.Timer.set_use_1hz_clock, .{ &config, enabled });
            self.requested_1hz_sync = config.requested_1hz_sync;
        }
        pub fn enable(self: *const Timer) error{Busy}!void {
            return mutate(true, always_on.Timer.enable, .{&self.configuration()});
        }
        pub fn set_time(self: *const Timer, value: u64) error{Busy}!void {
            return mutate(true, always_on.Timer.set_time, .{ &self.configuration(), value });
        }
        pub fn set_lposc_frequency(self: *const Timer, hz: u32) error{ Busy, FrequencyOutOfRange }!void {
            return mutate(true, always_on.Timer.set_lposc_frequency, .{ &self.configuration(), hz });
        }
        pub fn set_xosc_frequency(self: *const Timer, hz: u32) error{ Busy, FrequencyOutOfRange }!void {
            return mutate(true, always_on.Timer.set_xosc_frequency, .{ &self.configuration(), hz });
        }
    };

    pub const alarm = struct {
        pub const is_enabled = always_on.alarm.is_enabled;
        pub const get_time = always_on.alarm.get_time;
        pub const has_expired = always_on.alarm.has_expired;
        pub const get_power_up = always_on.alarm.get_power_up;

        pub fn enable() error{Busy}!void {
            return mutate(false, always_on.alarm.enable, .{});
        }
        pub fn disable() error{Busy}!void {
            return mutate(false, always_on.alarm.disable, .{});
        }
        pub fn set_time(value: u64, enable_alarm: bool) error{Busy}!void {
            return mutate(false, always_on.alarm.set_time, .{ value, enable_alarm });
        }
        pub fn clear_expired() error{Busy}!void {
            return mutate(false, always_on.alarm.clear_expired, .{});
        }
        pub fn clear_power_up() error{Busy}!void {
            return mutate(false, always_on.alarm.clear_power_up, .{});
        }
        pub fn set_power_up() error{Busy}!void {
            return mutate(false, always_on.alarm.set_power_up, .{});
        }
    };

    pub const irq = struct {
        pub fn enable() error{Busy}!void {
            return mutate(false, always_on.irq.enable, .{});
        }
        pub fn disable() error{Busy}!void {
            return mutate(false, always_on.irq.disable, .{});
        }
    };
};
