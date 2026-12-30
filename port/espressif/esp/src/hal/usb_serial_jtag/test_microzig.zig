const std = @import("std");

pub const Allocator = @import("core-allocator");
pub const drivers = @import("drivers");
pub const config = .{ .chip_name = "ESP32-C6" };

pub const radio_test = struct {
    pub var clock_source: u2 = 1;
    pub threadlocal var in_isr = false;
    pub var on_unmask: ?*const fn () void = null;

    pub const Mutex = struct {
        inner: std.Io.Mutex = .init,
        pub fn lock(self: *@This()) void {
            self.inner.lockUncancelable(std.testing.io);
        }
        pub fn unlock(self: *@This()) void {
            self.inner.unlock(std.testing.io);
        }
    };
};

const radio = @import("hal-under-test").radio;
const radio_options = @import("test-radio-options");
pub const pair_lifecycle_fixture = @hasDecl(radio_options, "pair_lifecycle_fixture") and radio_options.pair_lifecycle_fixture;
pub const portable_phy_test = if (@hasDecl(radio_options, "portable_phy")) radio_options.portable_phy else false;

// The host application has a configured listener. Individual probes can
// temporarily replace it without changing the HAL's dispatch path.
pub var observed_wifi_event: ?*i32 = null;
pub var wifi_listener: *const fn (radio.wifi.Event) void = configured_listener;
fn configured_listener(event: radio.wifi.Event) void {
    if (observed_wifi_event) |id| id.* = @backingInt(@as(radio.wifi.EventType, event));
}

fn on_wifi_event(event: radio.wifi.Event) void {
    wifi_listener(event);
}

pub var observed_wifi_packets: usize = 0;

fn on_wifi_rx(comptime _: radio.wifi.Interface, _: []const u8) void {
    observed_wifi_packets += 1;
}

fn on_wifi_tx(_: radio.wifi.Interface, _: []const u8, _: bool) void {
    observed_wifi_packets += 1;
}

pub const options = .{ .hal = .{
    .radio = .{
        .wifi = radio.wifi.Options{ .on_event = on_wifi_event, .on_packet_received = on_wifi_rx, .on_packet_transmitted = on_wifi_tx },
        .radios = radio.Radios{ .wifi = radio_options.wifi, .ble = radio_options.coex, .ieee802154 = radio_options.coex },
        .fail_stop_on_allocation_failure = @hasDecl(radio_options, "fail_stop") and radio_options.fail_stop,
    },
    .rtos = .{
        .enable = true,
        .priority_bits = 4,
        .tick_freq = @import("hal-under-test").rtos.TickFrequency.from_hz(1000),
        .ready_queue_force_no_buckets = false,
        .preempt_same_priority_tasks_on_tick = false,
        .paint_stack_byte = @as(?u8, 0xa5),
        .cpu_interrupt = struct {
            pub fn set_pending(_: bool) void {}
        },
    },
} };

pub const interrupt = struct {
    threadlocal var enabled: bool = true;
    enable_on_leave: bool,

    pub fn globally_enabled() bool {
        return enabled;
    }

    pub fn enter_critical_section() @This() {
        const previous = enabled;
        enabled = false;
        return .{ .enable_on_leave = previous };
    }

    pub fn leave(self: @This()) void {
        if (self.enable_on_leave) {
            enabled = true;
            if (radio_test.on_unmask) |callback| callback();
        }
    }
};

pub const cpu = struct {
    pub const Interrupt = enum { interrupt30 };
    pub const interrupt = struct {
        pub const Source = enum(u7) { _ };
    };
};
