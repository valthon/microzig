//! Opted-in C3 sleep API. The stock light-sleep types keep their original layout.
const light = @import("sleep.zig");

pub const GPIO_Wake = light.GPIO_Wake;
pub const Step = light.Step;
pub const USB_Policy = light.USB_Policy;
pub const Error = light.Error;
pub const rtc_ticks = light.rtc_ticks;

pub const Config = struct {
    usb_policy: USB_Policy = .refuse,
    /// Bus reset wait and caller-owned attachment history for
    /// .detach_and_wait_for_host; pass the same .attachment to every sleep.
    usb_reattach: @FieldType(light.Config, "usb_reattach") = .{},
    /// Optional diagnostic trace with interrupts masked. Keep it bounded; no
    /// logging or waits on sleep-affected peripherals. GPIO beacons may use
    /// SYSTIMER unit 0, which must keep counting while the CPU runs.
    trace: ?*const fn (Step) void = null,
    /// Captured before acknowledging a wake/reject, including on Rejected or
    /// Timeout. Deep sleep also records refusals before requesting sleep.
    diagnostics: ?*Diagnostics = null,

    /// Relative RTC_SLOW_CLK ticks, 1 .. 2^47-1. Calibrate the slow clock
    /// against an independent clock when a wall-clock duration is required.
    timer_ticks: ?u48 = null,
    /// Configure the pad's input, pull and SLP_SEL before calling. No edge is
    /// required: a level already asserted can wake the chip (§5.10.1, §9.4.3).
    gpio: ?GPIO_Wake = null,

    /// Deep sleep only. Mutually exclusive with gpio.
    deep_gpio: ?Deep_GPIO_Wake = null,
    /// GPIO0/1 are free of a crystal, external 32 kHz input and other owners.
    deep_gpio01_available: u2 = 0,
};

/// Multiple enabled sources can assert together; preserve both cause bits.
pub const WakeCause = struct {
    timer: bool,
    gpio: bool,
    raw: u17,
    gpio_mask: u6 = 0,
};

pub const Diagnostics = struct {
    /// Deep-sleep refusal snapshot captured before rollback.
    refusal: ?@import("sleep_c3_plan.zig").Refusal = null,
    wake: u17 = 0,
    reject: u18 = 0,
    interrupt_raw: u32 = 0,
    /// On return, true for a fresh bus reset, false on reset-wait timeout,
    /// and null when no reset wait ran. Also populated on a returning error.
    usb_bus_reset: ?bool = null,
    timer_entry_ticks: ?u48 = null,
    timer_compare_readback: ?u48 = null,
};

const deep = @import("sleep_c3_deep.zig");
pub const Deep_GPIO_Wake = deep.Deep_GPIO_Wake;
pub const BootCause = deep.BootCause;
pub const ResetReason = deep.ResetReason;
pub const startup = deep.startup;
pub const wake_cause = deep.wake_cause;
pub const retained_section = deep.retained_section;

/// Enter deep sleep after HAL init, with the application and peripherals quiesced.
/// On success the RTC FSM owns the transition and execution restarts through ROM.
/// For a stalled FSM with the RTC watchdog paused in sleep, recovery needs an external RTC-domain reset.
/// This follows ESP-IDF v6.1.1 esp_hw_support/port/esp32c3/rtc_sleep.c:245–250.
/// Serialize sleep against USB users and shutdown. Quiesce direct and
/// call-driven TX through return. An enabled port that the logger cannot
/// detach, including a service raw TX grant, returns UsbSerialJtagActive.
pub fn enter_deep_sleep(config: Config) Error!noreturn {
    return deep.enter(config, null);
}

/// Example-only handoff breadcrumb and optional GPIO stimulus after the last refusal check.
/// Uses the same USB serialization and admission as enter_deep_sleep.
pub const Bench = deep.Bench;
pub const enter_deep_sleep_bench = deep.enter;
pub const PadProbe = deep.PadProbe;
pub const probe_wake_pad = deep.probe_wake_pad;

/// Serialize sleep against USB users and shutdown. Quiesce direct and
/// call-driven TX through return. An enabled port that the logger cannot
/// detach, including a service raw TX grant, returns UsbSerialJtagActive.
pub fn enter_light_sleep(config: Config) Error!WakeCause {
    const cause = try light.enter_light_sleep_with_diagnostics(.{
        .usb_policy = config.usb_policy,
        .usb_reattach = config.usb_reattach,
        .trace = config.trace,
        .timer_ticks = config.timer_ticks,
        .gpio = config.gpio,
    }, config.diagnostics);
    return .{ .timer = cause.timer, .gpio = cause.gpio, .raw = cause.raw };
}
