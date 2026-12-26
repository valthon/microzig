const mock = @import("test_microzig.zig");
pub const chip = mock.chip;
pub const cpu = mock.cpu;
pub const mmio = @import("core").mmio;
pub const drivers = mock.drivers;
pub const interrupt = mock.interrupt;
pub const can1_model = mock.can1_model;
const fixture = @import("fixture");
pub const config = .{ .has_board = fixture.has_board or fixture.yd_board };
pub const HAL_Options = hal.HAL_Options;
pub const has_root_init = fixture.root;
/// The test runner is the root, so the CAN fixture declares `ch32v_can` here.
pub const test_ch32v_can = if (fixture.can1) .can1 else .none;
pub const options = .{
    .hal = HAL_Options{
        .use_tim2_timebase = fixture.use_tim2_timebase,
        .timebase = if (fixture.no_time) .none else null,
        .clock_preset = switch (fixture.preset) {
            .board => hal.clocks.driver.board_preset(),
            .adopt => null,
            .hsi => .{ .source = .hsi, .target_frequency = 48_000_000 },
            .crystal, .bypass => .{
                .source = .hse,
                .hse_frequency = 12_000_000,
                .target_frequency = 12_000_000,
                .hse_mode = if (fixture.preset == .crystal) .crystal else .bypass,
            },
        },
    },
};
pub const board = if (fixture.yd_board) @import("yd_board") else struct {
    pub const clock_preset = @import("test_root").test_hal.clocks.driver.Preset{
        .source = .hse,
        .hse_frequency = 12_000_000,
        .target_frequency = 12_000_000,
        .hse_mode = if (fixture.preset == .bypass) .bypass else .crystal,
    };
};
pub const hal = @import("test_root").test_hal;
