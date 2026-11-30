const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const case = @import("ownership_test").case;

pub const microzig_options: microzig.Options = .{
    .hal = .{
        .ble = true,
        .ieee802154 = switch (case) {
            .ieee802154_init, .ieee802154_radio_interrupt, .ieee802154_timer_interrupt => true,
            else => false,
        },
    },
};
pub const std_options = microzig.std_options(.{});
pub const panic = microzig.panic;

comptime {
    if (case == .available) {
        microzig.export_startup();
        std.debug.assert(!@hasField(hal.timer.Timer, "timer0"));
        std.debug.assert(!@hasField(hal.rtc.Rtc, "rtc1"));
        std.debug.assert(hal.timer.Timer.interrupt(.timer1) == .TIMER1);
        std.debug.assert(hal.rtc.Rtc.interrupt(.rtc2) == .RTC2);
        std.debug.assert(hal.default_interrupts.RTC0 == null);
        std.debug.assert(hal.default_interrupts.RTC1 != null);
        std.debug.assert(!@hasDecl(hal.time, "read_unchecked"));
        std.debug.assert(!@hasDecl(hal.time, "rtc_interrupt"));
        @export(&check_ppi, .{ .name = "check_ppi" });
    } else {
        // Startup references both radio handlers. Compile only the selected call.
        @export(&negative_entry, .{ .name = "_start" });
    }
}

fn check_ppi(index: u32, channels: u32) callconv(.c) void {
    const channel: hal.ppi.Channel = @fromBackingInt(@as(u5, @truncate(index)));
    channel.enable();
    hal.ppi.Group.group0.set_channels(channels);
}

fn negative_entry() callconv(.c) noreturn {
    main();
    microzig.hang();
}

pub fn main() void {
    const region: hal.nvmc.Region = .{ .start = 0, .end = hal.nvmc.page_size };
    const deadline: microzig.drivers.time.Absolute = @fromBackingInt(0);
    switch (case) {
        .available => {
            _ = hal.time.get_time_since_boot();
            _ = region.read_word(0) catch unreachable;
        },
        .rng_fill => {
            var byte: [1]u8 = undefined;
            hal.rng.fill(&byte, .enabled, deadline) catch unreachable;
        },
        .temp_init => hal.temp.init(),
        .temp_read => _ = hal.temp.read(deadline) catch unreachable,
        .nvmc_write => region.write_word(0, 0) catch unreachable,
        .nvmc_erase => region.erase_page(0) catch unreachable,
        .hfxo_start => hal.clocks.hfxo.start(),
        .hfxo_stop => hal.clocks.hfxo.stop(),
        .lfclk_start => hal.clocks.lfclk.start(),
        .lfclk_stop => hal.clocks.lfclk.stop(),
        .lfclk_calibrate => hal.clocks.lfclk.calibrate(),
        .lfclk_set_source => hal.clocks.lfclk.set_source(.RC),
        .lfclk_get_source => _ = hal.clocks.lfclk.get_source(),
        .ieee802154_init => {
            var radio: hal.ieee802154.Radio = undefined;
            radio.init(.{}) catch unreachable;
        },
        .ieee802154_radio_interrupt => hal.ieee802154.radio_interrupt(),
        .ieee802154_timer_interrupt => hal.ieee802154.timer_interrupt(),
        .time_init => hal.time.init(),
        .time_start_ble => hal.time.start_ble() catch unreachable,
        .timer0 => _ = hal.timer.Timer.timer0,
        .rtc1 => _ = hal.rtc.Rtc.rtc1,
    }
}
